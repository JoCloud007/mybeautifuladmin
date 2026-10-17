"""Moteur d'analyse & scoring santé — de la matière brute aux constats.

Entrée : le sample transmis par le poller après la sonde de santé groupée
(collectors/health.py) — journal horodaté, vivacité des montages réseau,
processus en D/zombies, événements OOM — plus la matière « backups »
(tâches PBS/Proxmox, Hyper Backup Synology) et les moyennes récentes de
l'hypertable. Sortie : des constats persistés dans health_findings, des
scores de montage dans hosts.meta.health, un score global 0–100 publié
comme métrique health.score, et les notifications qui vont avec.

Deux mondes bien séparés :
  - les fonctions pures (classify_log, mount_analysis, process_analysis,
    backup_analysis, global_score) ne font aucune I/O et ne consultent ni
    la base ni l'horloge (tout est injectable) — testables hors serveur ;
  - analyze() orchestre : lit l'hôte, appelle les fonctions pures, applique
    l'upsert applicatif sur (host_id, signature), résout ce qui va mieux,
    écrit hosts.meta.health et publie bus + log_event + notify.dispatch.

Fenêtre de déduplication : un constat identique (même hôte, même signature)
vu moins de 24 h plus tôt incrémente count/last_seen au lieu de réinsérer
une ligne. Les notifications sont réduites au silence quand le constat est
acquitté, et rappelées seulement quand count double.
"""
from __future__ import annotations

import hashlib
import json
import logging
import re
import time
from typing import Any

from .bus import bus
from .db import execute, fetch_all, fetch_one

log = logging.getLogger("mba.health")

# --------------------------------------------------------------- constantes
WINDOW_SECONDS = 24 * 3600     # fenêtre de déduplication applicative (upsert)
RPO_HOURS_DEFAULT = 24.0       # RPO par défaut, surchargeable par hôte (meta)
D_STATE_SECONDS = 60           # processus en D depuis > 60 s → constat
D_STATE_CRITICAL_SECONDS = 600 # au-delà de 10 min en D : critique
ZOMBIE_THRESHOLD = 5           # > 5 zombies → constat
MOUNT_CRITICAL_KO = 2          # KO consécutives avant passage en critique
MOUNT_WINDOW_SECONDS = 7 * 24 * 3600   # fenêtre glissante du ratio OK 7 j
LOAD_MULTIPLIER = 4            # load.1 > 4 × nb CPU …
CPU_STALL_PERCENT = 20         # … avec cpu.usage < 20 % soutenu …
CPU_STALL_SECONDS = 300        # … pendant 5 min
PROC_CACHE_SIZE = 30           # top PID conservés dans meta.health.procs_prev
LOG_SEEN_MAX = 400             # borne mémoire des signatures/empreintes vues
SEEN_PRUNE_TO = 280
LOG_COUNT_MAX = 500            # garde-fou volumétrie par constat

SCORE_PER_CRITICAL = 15
SCORE_PER_WARNING = 5
SCORE_PER_MOUNT_KO = 25
SCORE_PER_BACKUP_ISSUE = 30

# Famille log : règles de classification du journal (ordre significatif).
_LOG_RULES: list[tuple[str, re.Pattern[str]]] = [
    ("nfs", re.compile(r"nfs.*(?:not responding|timed? ?out)|(?:nfs|mount).*timeout", re.I)),
    ("io", re.compile(r"blk_update_request|I/O error|EXT4-fs error"
                      r"|XFS .*(?:error|Corruption)|Buffer I/O error"
                      r"|critical medium error", re.I)),
    ("oom", re.compile(r"out of memory|oom-?killer|oom_kill|killed process", re.I)),
    ("segfault", re.compile(r"segfault|general protection(?: fault)?", re.I)),
    ("zfsraid", re.compile(r"\bZFS\b|\bzfs\b|\bmd/raid|\bmdadm\b", re.I)),
    ("systemd", re.compile(r"systemd\[\d+\].*failed|Failed to start"
                           r"|Unit entered failed state|Failed with result", re.I)),
    ("network", re.compile(r"link is not ready|NIC Link is Down|link down"
                           r"|NetworkManager.*failed|Name or service not known"
                           r"|connection (?:reset|timed out)", re.I)),
    ("auth", re.compile(r"Failed password|authentication failure|Invalid user"
                        r"|Connection closed by authenticating"
                        r"|maximum authentication attempts", re.I)),
    # Patterns génériques des outils de sauvegarde pilotés par cron/systemd
    # (hors PBS/PVE/DSM) : ils ne passent par aucune API, mais leur journal
    # parle.
    ("backup", re.compile(r"rsync error|rsync: (?:connection unexpectedly closed"
                          r"|write failed|read error|failed to (?:set|create|open))"
                          r"|restic.*(?:fatal|error|failed)|restic: exit status"
                          r"|\bborg(?:backup)?.*(?:error|failed|exception)", re.I)),
]
_LOG_TITLES = {
    "nfs": "Timeout NFS",
    "io": "Erreur I/O disque",
    "oom": "Mémoire épuisée (OOM killer)",
    "segfault": "Segfault",
    "zfsraid": "ZFS/RAID : événement anormal",
    "systemd": "Service systemd en échec",
    "network": "Erreur réseau",
    "auth": "Échecs d'authentification (agrégé)",
    "backup": "Outil de sauvegarde en échec (rsync/restic/borg)",
}
_LOG_SEVERITY = {
    "nfs": "warning", "io": "critical", "oom": "critical", "segfault": "warning",
    "zfsraid": "critical", "systemd": "warning", "network": "warning", "auth": "info",
    "backup": "critical",
}
# L'authentification est agrégée en un seul constat par hôte (pas une
# signature par tentative, sinon chaque mot de passe tapé ferait une ligne).
_AUTH_SIGNATURE = "log.auth"

_SEVERITY_LABEL = {"critical": "critique", "warning": "avertissement", "info": "info"}

# Anti-répétition des notifications : (host_id, signature) → count au dernier
# envoi. Un rappel ne part que quand count double ; silence si acquitté.
_notified: dict[tuple[int, str], int] = {}


# ------------------------------------------------------------------ utilitaires
def normalize(message: str, limit: int = 96) -> str:
    """Signature normalisée stable : minuscules, chiffres neutralisés.

    Les PIDs, octets, adresses et horodatages varient d'une occurrence à
    l'autre : remplacés par « # » pour que la même panne produise toujours
    la même signature (donc un compteur qui monte, pas mille lignes).
    """
    slug = re.sub(r"\d+", "#", (message or "").lower())
    slug = re.sub(r"[^a-z0-9#]+", "_", slug).strip("_")
    return slug[:limit] or "divers"


def _ts(value: Any) -> float | None:
    """Epoch en secondes depuis un relevé hétérogène (int, float, str)."""
    try:
        num = float(value)
    except (TypeError, ValueError):
        return None
    return num if num > 0 else None


def _iso(epoch: float | None) -> str | None:
    if not epoch:
        return None
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(epoch))


def _prune_seen(seen: dict[str, float]) -> dict[str, float]:
    if len(seen) <= LOG_SEEN_MAX:
        return seen
    keep = sorted(seen.items(), key=lambda kv: kv[1], reverse=True)[:SEEN_PRUNE_TO]
    return dict(keep)


# --------------------------------------------------------- classification logs
def classify_log(entry: dict[str, Any]) -> tuple[str, dict[str, Any]] | None:
    """Classe une ligne de journal → (genre, qualificatifs) ou None.

    Pur : aucune I/O. Le genre « auth » marque les lignes à agréger en un
    seul constat par hôte (signature fixe log.auth).
    """
    message = entry.get("message") or ""
    if not message:
        return None
    # Les lignes OOM du noyau passent par les événements « oom » dédiés
    # (section @@oom de la sonde) : ne pas les compter deux fois.
    if entry.get("source") == "dmesg" and _LOG_RULES[2][1].search(message):
        return None
    for kind, pattern in _LOG_RULES:
        if pattern.search(message):
            return kind, {
                "title": _LOG_TITLES.get(kind, kind),
                "severity": _LOG_SEVERITY.get(kind, "warning"),
            }
    return None


def classify_logs(logs: list[dict[str, Any]], oom: list[dict[str, Any]],
                  seen: dict[str, float], now: float,
                  ) -> tuple[list[dict[str, Any]], dict[str, float]]:
    """Agrège les lignes de journal en constats dédupliqués par timestamp.

    La sonde relit 24 h de journal à chaque passage : une ligne déjà vue
    (ts ≤ dernier ts vu pour sa signature) n'incrémente pas le compteur.
    Les lignes sans horodatage convertible (dmesg monotone) sont dédupliquées
    par empreinte du texte brut. Renvoie (constats, seen mis à jour) — pur.
    """
    seen = dict(seen)
    specs: dict[str, dict[str, Any]] = {}

    def account(sig: str, line: dict[str, Any], severity: str, title: str) -> None:
        ts = line.get("ts")
        raw_key = None
        if ts is None:
            raw_key = "raw:" + hashlib.sha1(
                (line.get("raw") or line.get("message") or "").encode()).hexdigest()[:16]
            if raw_key in seen:
                return
        elif ts <= seen.get(sig, 0.0):
            return
        acc = specs.setdefault(sig, {
            "family": "log", "signature": sig, "severity": severity, "title": title,
            "detail": "", "source_ref": None, "count": 0, "ts": 0.0, "lines": [],
        })
        acc["count"] += 1
        acc["ts"] = max(acc["ts"], ts or 0.0)
        if len(acc["lines"]) < 3:
            acc["lines"].append((line.get("message") or "")[:200])
        if ts is not None:
            seen[sig] = max(seen.get(sig, 0.0), ts)
        elif raw_key:
            seen[raw_key] = now

    for line in logs or []:
        matched = classify_log(line)
        if not matched:
            continue
        kind, qualif = matched
        sig = _AUTH_SIGNATURE if kind == "auth" \
            else f"log.{kind}.{normalize(line.get('message') or '')}"
        account(sig, line, qualif["severity"], qualif["title"])

    for event in oom or []:
        proc = str(event.get("process") or "kernel")
        sig = f"log.oom.{normalize(proc)}"
        account(sig, {"message": event.get("message") or f"OOM : {proc} tué",
                      "raw": event.get("message"), "ts": event.get("ts")},
                "critical", f"OOM killer : {proc} tué")

    for spec in specs.values():
        spec["detail"] = "\n".join(spec.pop("lines"))
        ts = spec.get("ts") or 0.0
        spec["source_ref"] = f"journal:{int(ts)}" if ts else None
        spec["count"] = min(spec["count"], LOG_COUNT_MAX)
    return list(specs.values()), _prune_seen(seen)


# --------------------------------------------------------- santé des montages
def mount_entry_score(entry: dict[str, Any], ok: bool, now: float) -> dict[str, Any]:
    """Met à jour une entrée de suivi de montage et recalcule son score.

    Score glissant : 100 × (0.5 ^ KO consécutives) × ratio OK sur 7 j
    (fenêtre remise à zéro au-delà). Pur : l'horloge est passée en argument.
    """
    since = _ts(entry.get("since")) or now
    if now - since > MOUNT_WINDOW_SECONDS:
        since, entry["ok_count"], entry["total_count"] = now, 0, 0
    entry["since"] = since
    entry["total_count"] = int(entry.get("total_count") or 0) + 1
    if ok:
        entry["ok_count"] = int(entry.get("ok_count") or 0) + 1
        entry["consecutive_ko"] = 0
        entry["last_ok"] = _iso(now)
    else:
        entry["consecutive_ko"] = int(entry.get("consecutive_ko") or 0) + 1
        entry["last_ko"] = _iso(now)
    total = max(1, int(entry.get("total_count") or 1))
    ratio = int(entry.get("ok_count") or 0) / total
    entry["ok_ratio_7d"] = round(ratio, 4)
    entry["score"] = round(100.0 * (0.5 ** int(entry.get("consecutive_ko") or 0)) * ratio, 1)
    return entry


def mount_analysis(mounts: list[dict[str, Any]], prev: dict[str, dict[str, Any]],
                   now: float) -> tuple[dict[str, dict[str, Any]], list[dict[str, Any]], list[str]]:
    """Vivacité des montages réseau → (entrées meta, constats, retours OK).

    STALE (stale file handle) et KO produisent des constats ; le passage en
    critique attend MOUNT_CRITICAL_KO échecs consécutifs. Un montage suivi
    dans meta mais absent du relevé (démonté, noauto après reboot…) donne un
    constat « absent ». Un retour OK clôt les constats du montage et déclenche
    la notification de remontée côté orchestrateur.
    """
    entries: dict[str, dict[str, Any]] = {}
    findings: list[dict[str, Any]] = []
    recovered: list[str] = []

    probed = {m.get("mount") for m in mounts or [] if m.get("mount")}
    for name in prev:
        if name not in probed and probed:
            findings.append({
                "family": "mount", "signature": f"mount.{name}.absent",
                "severity": "warning", "count": 1, "ts": now,
                "title": f"Montage absent : {name}",
                "detail": "Absent du relevé /proc/mounts (démonté, option noauto, "
                          "ou inventaire incomplet).",
                "source_ref": "proc-mounts",
            })

    for m in mounts or []:
        name = m.get("mount") or ""
        if not name:
            continue
        status = m.get("status") or "KO"
        ok = status == "OK"
        entry = mount_entry_score(dict(prev.get(name) or {"fstype": None, "device": None}),
                                  ok, now)
        entry["status"] = status
        entry["fstype"] = m.get("fstype") or entry.get("fstype")
        entry["device"] = m.get("device") or entry.get("device")
        entry["error"] = m.get("error")
        entries[name] = entry

        if ok:
            if int((prev.get(name) or {}).get("consecutive_ko") or 0) > 0:
                recovered.append(name)
            continue
        error = (m.get("error") or "injoignable").strip()
        if status == "STALE":
            findings.append({
                "family": "mount", "signature": f"mount.{name}.stale",
                "severity": "critical", "count": 1, "ts": now,
                "title": f"Montage périmé (stale file handle) : {name}",
                "detail": f"Stale file handle sur {name} ({m.get('fstype')}) : {error}",
                "source_ref": "mountstat",
            })
            continue
        consecutive = int(entry.get("consecutive_ko") or 0)
        findings.append({
            "family": "mount", "signature": f"mount.{name}.ko",
            "severity": "critical" if consecutive >= MOUNT_CRITICAL_KO else "warning",
            "count": 1, "ts": now,
            "title": f"Montage injoignable : {name}",
            "detail": f"{name} ({m.get('fstype')}) injoignable — {error} "
                      f"({consecutive} échec(s) consécutif(s), score {entry.get('score')})",
            "source_ref": "mountstat",
        })
    return entries, findings, recovered


# --------------------------------------------------------- détection de freeze
def process_analysis(health: dict[str, Any], prev_procs: list[dict[str, Any]] | None,
                     ncpu: int, cpu_avg: float | None, load_avg: float | None,
                     mounts_ko: list[str], now: float,
                     ) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    """Freeze process : D > 60 s, zombies, stall charge/CPU, CPU figé.

    Le cache procs_prev (top 30 PID en D/Z, stocké dans hosts.meta.health)
    permet de repérer les mêmes PID bloqués sur deux sondes consécutives —
    signe d'un CPU figé plutôt que d'un ralentissement passager. Renvoie
    (constats, cache procs pour la passe suivante) — pur.
    """
    findings: list[dict[str, Any]] = []
    d_state = health.get("d_state") or []
    zombies = health.get("zombies") or []

    correlation = ""
    if mounts_ko:
        correlation = (f" Corrélé aux montages KO (même hôte, même relevé) : "
                       f"{', '.join(mounts_ko)}.")

    for proc in d_state:
        etimes = int(proc.get("etimes") or 0)
        if etimes < D_STATE_SECONDS:
            continue
        comm = (proc.get("comm") or "?").strip()
        sig = f"process.dstate.{normalize(comm)}"
        findings.append({
            "family": "process", "signature": sig,
            "severity": "critical" if etimes >= D_STATE_CRITICAL_SECONDS else "warning",
            "count": 1, "ts": now,
            "title": f"Processus bloqué en D : {comm}",
            "detail": f"PID {proc.get('pid')} ({comm}) en D depuis {etimes}s "
                      f"(wchan: {proc.get('wchan') or '?'}).{correlation}",
            "source_ref": f"pid:{proc.get('pid')}",
        })

    if len(zombies) > ZOMBIE_THRESHOLD:
        comms = ", ".join(sorted({str(z.get("comm") or "?") for z in zombies})[:5])
        findings.append({
            "family": "process", "signature": "process.zombies",
            "severity": "warning", "count": 1, "ts": now,
            "title": f"{len(zombies)} processus zombies",
            "detail": f"{len(zombies)} zombies (> {ZOMBIE_THRESHOLD}) : {comms}…{correlation}",
            "source_ref": "ps",
        })

    if (cpu_avg is not None and load_avg is not None and ncpu > 0
            and load_avg > LOAD_MULTIPLIER * ncpu and cpu_avg < CPU_STALL_PERCENT):
        findings.append({
            "family": "process", "signature": "process.load_stall",
            "severity": "critical", "count": 1, "ts": now,
            "title": "Charge élevée sans activité CPU (stall I/O)",
            "detail": f"load.1 moyen {load_avg:.1f} > {LOAD_MULTIPLIER}×{ncpu} CPU sur "
                      f"{CPU_STALL_SECONDS // 60} min, cpu.usage moyen {cpu_avg:.1f}% "
                      f"< {CPU_STALL_PERCENT}%.{correlation}",
            "source_ref": "metrics",
        })

    prev_pids = sorted(int(p.get("pid") or 0) for p in (prev_procs or [])
                       if str(p.get("stat") or "").startswith("D"))
    cur_pids = sorted(int(p.get("pid") or 0) for p in d_state)
    if prev_pids and cur_pids and prev_pids == cur_pids:
        findings.append({
            "family": "process", "signature": "process.frozen",
            "severity": "critical", "count": 1, "ts": now,
            "title": "CPU figé : mêmes processus bloqués sur deux sondes",
            "detail": f"Les mêmes PIDs ({', '.join(map(str, cur_pids[:8]))}…) sont en D "
                      f"sur deux sondes consécutives — machine possiblement figée."
                      f"{correlation}",
            "source_ref": "procs_prev",
        })

    cache = sorted([*d_state, *zombies], key=lambda p: int(p.get("etimes") or 0),
                   reverse=True)[:PROC_CACHE_SIZE]
    procs_prev = [{"pid": p.get("pid"), "comm": (p.get("comm") or "")[:40],
                   "stat": p.get("stat"), "etimes": p.get("etimes")} for p in cache]
    return findings, procs_prev


# ---------------------------------------------------------- santé sauvegardes
def _backup_item(item: dict[str, Any]) -> dict[str, Any] | None:
    """Normalise une tâche de sauvegarde (PBS, Proxmox, Hyper Backup) — pur.

    PBS/Proxmox : entrées de type « backup »/« vzdump » (les verify/sync/prune
    ne prouvent rien sur la fraîcheur des données). Synology : tâches Hyper
    Backup avec leur historique (last_backup/last_attempt/last_result). Les
    invités Proxmox sans tâche sont ignorés (pas d'information temporelle).
    """
    source = str(item.get("source") or "host").lower()
    ttype = str(item.get("type") or "").lower()
    if "upid" in item or ttype in ("backup", "vzdump"):
        if ttype not in ("backup", "vzdump"):
            return None
        label = str(item.get("target") or item.get("vmid") or item.get("upid") or "?")
        status = str(item.get("status") or "").strip()
        started, ended = _ts(item.get("started")), _ts(item.get("ended"))
        upper = status.upper()
        running = upper in ("", "RUNNING") or (upper != "OK" and ended is None and started)
        return {
            "source": source, "key": f"{source}.{normalize(label)}", "label": label,
            "last_success": started if upper == "OK" else None,
            "last_attempt": started or ended,
            "failed": bool(upper) and upper != "OK" and not running,
            "running": running, "result": status or None,
        }
    if "state" in item or "last_result" in item:  # Hyper Backup Synology
        label = str(item.get("name") or item.get("target") or item.get("id") or "?")
        result = str(item.get("last_result") or item.get("state") or "").lower()
        last_ok = _ts(item.get("last_backup"))
        last_try = _ts(item.get("last_attempt")) or last_ok
        enabled = item.get("enabled", True)
        return {
            "source": source, "key": f"{source}.{normalize(label)}", "label": label,
            "last_success": last_ok if result in ("", "success", "ok") else None,
            "last_attempt": last_try,
            "failed": bool(result) and result not in ("success", "ok") and bool(last_try)
                      and enabled is not False,
            "running": result in ("running", "in progress"),
            "result": result or None,
        }
    return None


def backup_analysis(backups: list[dict[str, Any]], prev_state: dict[str, Any],
                    rpo_hours: float, now: float,
                    ) -> tuple[list[dict[str, Any]], dict[str, Any], set[str]]:
    """Fraîcheur des sauvegardes → constats failed / LATE / NEVER — pur.

    Historique : meta.health.backups_state garde, par tâche, le dernier
    succès connu — une absence de sauvegarde réussie depuis plus de RPO est
    donc détectée même quand la liste des tâches récentes a pivoté.
    Renvoie (constats, nouvel état, clés fraîches à résoudre).
    """
    rpo = max(1.0, float(rpo_hours)) * 3600.0
    state: dict[str, Any] = dict(prev_state or {})
    for key, entry in list(state.items()):
        if not isinstance(entry, dict):
            state.pop(key, None)

    by_key: dict[str, dict[str, Any]] = {}
    for item in backups or []:
        norm = _backup_item(item)
        if not norm:
            continue
        acc = by_key.setdefault(norm["key"], {"source": norm["source"], "label": norm["label"],
                                              "last_success": None, "last_attempt": None,
                                              "failed": False, "running": False,
                                              "result": None})
        acc["last_success"] = max(_ts(acc.get("last_success")) or 0,
                                  _ts(norm.get("last_success")) or 0) or None
        # La dernière tentative prime : une tâche récemment réussie efface un
        # échec plus ancien (sinon l'échec resterait collé aux constats).
        if (_ts(norm.get("last_attempt")) or 0) >= (_ts(acc.get("last_attempt")) or 0):
            acc["last_attempt"] = norm.get("last_attempt")
            acc["failed"] = norm["failed"]
            acc["running"] = norm.get("running", False)
            acc["result"] = norm.get("result")
            if norm.get("last_success"):
                acc["last_success"] = norm["last_success"]

    findings: list[dict[str, Any]] = []
    fresh: set[str] = set()
    for key, acc in by_key.items():
        last_ok = acc.get("last_success")
        known = state.get(key)
        if isinstance(known, dict):
            last_ok = max(_ts(last_ok) or 0, _ts(known.get("last_success")) or 0) or None
        state[key] = {"label": acc["label"], "source": acc["source"],
                      "last_success": last_ok, "updated": _iso(now)}

        if acc.get("running"):
            fresh.add(key)
            continue
        age = (now - last_ok) if last_ok else None
        if acc["failed"]:
            findings.append({
                "family": "backup", "signature": f"backup.{key}.failed",
                "severity": "critical", "count": 1, "ts": now,
                "title": f"Sauvegarde en échec : {acc['label']}",
                "detail": f"Dernière tentative ({acc['source']}) : "
                          f"{acc.get('result') or 'échec'}."
                          + (f" Dernier succès : {_iso(last_ok)}." if last_ok
                             else " Aucun succès connu."),
                "source_ref": acc["source"],
            })
        elif last_ok is None:
            findings.append({
                "family": "backup", "signature": f"backup.{key}.never",
                "severity": "warning", "count": 1, "ts": now,
                "title": f"Aucune sauvegarde réussie : {acc['label']}",
                "detail": f"Aucune preuve de sauvegarde réussie pour {acc['label']} "
                          f"({acc['source']}), ni dans l'historique connu.",
                "source_ref": acc["source"],
            })
        elif age is not None and age > rpo:
            findings.append({
                "family": "backup", "signature": f"backup.{key}.late",
                "severity": "critical" if age > 3 * rpo else "warning",
                "count": 1, "ts": now,
                "title": f"Sauvegarde en retard : {acc['label']}",
                "detail": f"Dernier succès il y a {age / 3600:.1f} h (RPO {rpo_hours:g} h), "
                          f"source {acc['source']}.",
                "source_ref": acc["source"],
            })
        else:
            fresh.add(key)

    # Historique : une tâche connue qui disparaît des relevés reste surveillée
    # (absence de sauvegarde réussie détectée face à l'historique).
    for key, entry in state.items():
        if key in by_key or not isinstance(entry, dict):
            continue
        last_ok = _ts(entry.get("last_success"))
        if last_ok and now - last_ok > rpo:
            age = now - last_ok
            findings.append({
                "family": "backup", "signature": f"backup.{key}.late",
                "severity": "critical" if age > 3 * rpo else "warning",
                "count": 1, "ts": now,
                "title": f"Sauvegarde en retard : {entry.get('label') or key}",
                "detail": f"Dernier succès il y a {age / 3600:.1f} h (RPO {rpo_hours:g} h), "
                          f"tâche plus visible dans les relevés récents.",
                "source_ref": entry.get("source"),
            })
    return findings, state, fresh


def global_score(critical: int, warnings: int, mount_ko: int,
                 backup_issues: int) -> int:
    """Score global 0–100 — pur.

    −15 par constat critique actif, −5 par avertissement (hors familles
    mount/backup, pour ne pas compter deux fois), −25 par montage KO,
    −30 par sauvegarde en retard ; plafonné à [0, 100].
    """
    score = 100 - SCORE_PER_CRITICAL * critical - SCORE_PER_WARNING * warnings \
        - SCORE_PER_MOUNT_KO * mount_ko - SCORE_PER_BACKUP_ISSUE * backup_issues
    return max(0, min(100, int(score)))


# ------------------------------------------------------------- persistance
async def _upsert(host_id: int, spec: dict[str, Any], now: float
                  ) -> tuple[int, bool, bool] | None:
    """Upsert applicatif sur (host_id, signature) dans une fenêtre de 24 h.

    Un constat ouvert identique vu il y a moins de 24 h voit son count et
    son last_seen incrémentés au lieu de réinsérer une ligne. Renvoie
    (count, nouveau, acquitté) ou None en cas d'erreur.
    """
    signature = spec["signature"]
    count_inc = min(int(spec.get("count") or 1), LOG_COUNT_MAX)
    try:
        row = await fetch_one(
            "SELECT id, time, count, acknowledged_at FROM health_findings "
            "WHERE host_id = :h AND signature = :s AND resolved_at IS NULL "
            "AND last_seen > now() - make_interval(secs => :w) "
            "ORDER BY last_seen DESC LIMIT 1",
            {"h": host_id, "s": signature, "w": WINDOW_SECONDS},
        )
        if row:
            new_count = int(row["count"] or 0) + count_inc
            await execute(
                "UPDATE health_findings SET count = :c, last_seen = to_timestamp(:ts), "
                "severity = :sev, title = :t, detail = :d, source_ref = :ref "
                "WHERE id = :id AND time = :time",
                {"c": new_count, "ts": now, "sev": spec["severity"], "t": spec["title"],
                 "d": spec.get("detail"), "ref": spec.get("source_ref"),
                 "id": row["id"], "time": row["time"]},
            )
            return new_count, False, bool(row["acknowledged_at"])
        await execute(
            "INSERT INTO health_findings (time, host_id, family, signature, severity, "
            "title, detail, source_ref, count, first_seen, last_seen) "
            "VALUES (to_timestamp(:ts), :h, :f, :s, :sev, :t, :d, :ref, :c, "
            "to_timestamp(:ts), to_timestamp(:ts))",
            {"ts": now, "h": host_id, "f": spec["family"], "s": signature,
             "sev": spec["severity"], "t": spec["title"], "d": spec.get("detail"),
             "ref": spec.get("source_ref"), "c": count_inc},
        )
        return count_inc, True, False
    except Exception as exc:  # noqa: BLE001
        log.warning("health_findings (%s/%s) : %s", host_id, signature, exc)
        return None


async def _emit(host_id: int, host_name: str, spec: dict[str, Any], count: int,
                is_new: bool, acknowledged: bool, resolved: bool = False) -> None:
    """bus + log_event + notify.dispatch, avec déduplication par signature."""
    from .poller import log_event  # import paresseux (évite tout cycle)

    payload = {"host_id": host_id, "host": host_name, "family": spec["family"],
               "signature": spec["signature"], "severity": spec.get("severity") or "info",
               "title": spec["title"], "count": count, "resolved": resolved}
    bus.publish("health", payload)

    if resolved:
        await log_event(host_id, "info", "santé",
                        f"Résolu : {spec['title']} ({host_name})",
                        {"signature": spec["signature"]})
        # Notification de remontée : le retour à la normale se signale aussi
        # par courriel (dédupliqué par signature + suffixe recovery).
        from . import notify
        await notify.dispatch(
            "health_finding",
            f"{host_name} : {spec['title']} — résolu",
            notify.format_event(host_name, "info", f"Résolu : {spec['title']}.",
                                {"signature": spec["signature"]}),
            dedupe_key=f"health:{host_id}:{spec['signature']}:recovery",
        )
        return

    await log_event(host_id, spec["severity"], "santé", spec["title"],
                    {"signature": spec["signature"],
                     "detail": (spec.get("detail") or "")[:800], "occurrences": count})

    # Notification : silence si acquitté ; sinon immédiate à la création et
    # rappel seulement quand le compteur double (anti-spam des sondes).
    key = (host_id, spec["signature"])
    last_notified = _notified.get(key, 0)
    if acknowledged or (not is_new and count < max(2, 2 * last_notified)):
        return
    _notified[key] = count
    from . import notify
    label = _SEVERITY_LABEL.get(spec["severity"], spec["severity"])
    await notify.dispatch(
        "health_finding",
        f"{host_name} : {spec['title']}",
        notify.format_event(host_name, label, spec["title"],
                            {"détail": (spec.get("detail") or "")[:600],
                             "occurrences": count, "famille": spec["family"]}),
        dedupe_key=f"health:{host_id}:{spec['signature']}",
    )


async def _resolve(host_id: int, signatures: list[str], host_name: str,
                   specs: dict[str, dict[str, Any]] | None = None,
                   family: str = "mount") -> int:
    """Clôture des constats ouverts pour les signatures données + remontée.

    Renvoie le nombre de signatures effectivement clôturées : pas de bus ni
    de notification « résolu » quand il n'y avait rien d'ouvert (le retour
    à la normale d'un montage jamais constaté KO ne fait pas de bruit).
    """
    signatures = [s for s in signatures if s]
    if not signatures:
        return 0
    try:
        rows = await fetch_all(
            "SELECT DISTINCT signature FROM health_findings "
            "WHERE host_id = :h AND resolved_at IS NULL "
            "AND signature = ANY(CAST(:sigs AS text[]))",
            {"h": host_id, "sigs": signatures},
        )
    except Exception as exc:  # noqa: BLE001
        log.warning("Résolution health_findings (%s) : %s", signatures, exc)
        return 0
    closed = [r["signature"] for r in rows]
    if not closed:
        return 0
    try:
        await execute(
            "UPDATE health_findings SET resolved_at = now() "
            "WHERE host_id = :h AND resolved_at IS NULL "
            "AND signature = ANY(CAST(:sigs AS text[]))",
            {"h": host_id, "sigs": closed},
        )
    except Exception as exc:  # noqa: BLE001
        log.warning("Résolution health_findings (%s) : %s", closed, exc)
        return 0
    for signature in closed:
        spec = (specs or {}).get(signature) or {
            "family": family, "signature": signature,
            "title": signature.replace(".", " ", 1),
        }
        await _emit(host_id, host_name, spec, 0, False, False, resolved=True)
    return len(closed)


# -------------------------------------------------------------- orchestration
async def _recent_avg(host_id: int, metrics: list[str], seconds: int
                      ) -> dict[str, float | None]:
    """Moyenne des dernières minutes pour quelques métriques (hypertable)."""
    try:
        rows = await fetch_all(
            "SELECT metric, avg(value) AS v FROM metrics "
            "WHERE host_id = :h AND metric = ANY(CAST(:ms AS text[])) "
            "AND time > now() - make_interval(secs => :s) GROUP BY metric",
            {"h": host_id, "ms": metrics, "s": seconds},
        )
    except Exception as exc:  # noqa: BLE001
        log.debug("Moyennes indisponibles (hôte %s) : %s", host_id, exc)
        return {m: None for m in metrics}
    out: dict[str, float | None] = {m: None for m in metrics}
    for row in rows:
        out[row["metric"]] = float(row["v"]) if row["v"] is not None else None
    return out


async def _unseen_process(host_id: int, seen: set[str]) -> list[str]:
    """Signatures process ouvertes non revues pendant cette passe."""
    try:
        rows = await fetch_all(
            "SELECT DISTINCT signature FROM health_findings "
            "WHERE host_id = :h AND family = 'process' AND resolved_at IS NULL",
            {"h": host_id},
        )
    except Exception as exc:  # noqa: BLE001
        log.debug("Constats process (hôte %s) : %s", host_id, exc)
        return []
    return [r["signature"] for r in rows if r["signature"] not in seen]


async def _resolve_log_age(host_id: int) -> None:
    """Un constat log non revu depuis 24 h (fenêtre de relecture) est résolu."""
    try:
        await execute(
            "UPDATE health_findings SET resolved_at = now() "
            "WHERE host_id = :h AND family = 'log' AND resolved_at IS NULL "
            "AND last_seen < now() - make_interval(secs => :w)",
            {"h": host_id, "w": WINDOW_SECONDS},
        )
    except Exception as exc:  # noqa: BLE001
        log.debug("Résolution log (hôte %s) : %s", host_id, exc)


async def analyze(host_id: int, sample: dict[str, Any]) -> None:
    """Point d'entrée appelé par le poller après chaque sonde de santé.

    Enchaîne : lecture hôte → fonctions pures → upserts/résolutions →
    meta.health (montages, procs_prev, log_seen, backups_state, score) →
    métrique health.score. Ne lève jamais : les erreurs sont logguées.
    """
    now = time.time()
    host = await fetch_one("SELECT id, name, meta FROM hosts WHERE id = :id",
                           {"id": host_id})
    if not host:
        return
    host_name = host["name"]
    meta = host.get("meta") or {}
    mh = dict(meta.get("health") or {})
    health = sample.get("health") if isinstance(sample.get("health"), dict) else {}
    backups = health.get("backups") or []

    # 1. Journal : classification + déduplication par timestamp.
    log_specs, log_seen = classify_logs(health.get("logs") or [], health.get("oom") or [],
                                        mh.get("log_seen") or {}, now)

    # 2. Montages réseau : scoring glissant + constats + retours à la normale.
    prev_mounts = dict(mh.get("mounts") or {})
    probed_mounts = health.get("mounts") or []
    mount_entries, mount_specs, recovered = mount_analysis(probed_mounts, prev_mounts, now)
    if probed_mounts or prev_mounts:
        # Un hôte sans montage réseau reste sans entrées ; un relevé vide
        # (sonde partielle) ne rase pas l'historique existant.
        mh["mounts"] = mount_entries or prev_mounts
    mounts_ko = [m.get("mount") for m in probed_mounts
                 if m.get("status") != "OK" and m.get("mount")]

    # 3. Processus : freeze, D > 60 s, zombies, stall charge/CPU.
    ncpu = int(meta.get("cpu_count") or sample.get("cpus") or 1) or 1
    averages = await _recent_avg(host_id, ["cpu.usage", "load.1"], CPU_STALL_SECONDS)
    proc_specs, procs_prev = process_analysis(
        health, mh.get("procs_prev"), ncpu, averages.get("cpu.usage"),
        averages.get("load.1"), mounts_ko, now)
    if health:
        mh["procs_prev"] = procs_prev
    proc_sigs = {s["signature"] for s in proc_specs}

    # 4. Sauvegardes : RPO par défaut 24 h, surchargeable par hôte
    #    (hosts.meta.health.rpo_hours).
    rpo = float(mh.get("rpo_hours") or meta.get("rpo_hours") or RPO_HOURS_DEFAULT)
    backup_specs, backup_state, fresh_keys = backup_analysis(
        backups, mh.get("backups_state") or {}, rpo, now)
    if backups or mh.get("backups_state"):
        mh["backups_state"] = backup_state
    backup_sigs = {s["signature"] for s in backup_specs}
    backup_fresh = {f"backup.{key}.{suffix}" for key in fresh_keys
                    for suffix in ("failed", "late", "never")}

    # 5. Persistance + émission (bus, log_event, notifications).
    for spec in (*log_specs, *mount_specs, *proc_specs, *backup_specs):
        result = await _upsert(host_id, spec, now)
        if result is None:
            continue
        count, is_new, acknowledged = result
        await _emit(host_id, host_name, spec, count, is_new, acknowledged)

    # 6. Résolutions : montage de retour OK (notification de remontée incluse),
    #    processus disparus, sauvegardes revenues à l'heure, journal ancien.
    if recovered:
        resolved_specs: dict[str, dict[str, Any]] = {}
        for name in recovered:
            for suffix, title in (
                    ("ko", f"Montage de nouveau accessible : {name}"),
                    ("stale", f"Stale file handle résolu : {name}"),
                    ("absent", f"Montage de retour : {name}")):
                sig = f"mount.{name}.{suffix}"
                resolved_specs[sig] = {"family": "mount", "signature": sig, "title": title}
        await _resolve(host_id, list(resolved_specs), host_name, resolved_specs)
    # Montage toujours sondé mais désormais OK : les constats ouverts de ce
    # montage (ko/stale) sont clôturés silencieusement (la remontée est déjà
    # notifiée par la branche « recovered »).
    ok_mounts = {m.get("mount") for m in probed_mounts if m.get("status") == "OK"}
    stale_mount_sigs = [
        f"mount.{name}.{suffix}" for name in prev_mounts for suffix in ("ko", "stale", "absent")
        if name in ok_mounts and f"mount.{name}.{suffix}" not in
        {s["signature"] for s in mount_specs}
    ]
    await _resolve(host_id, stale_mount_sigs, host_name,
                   {s: {"family": "mount", "signature": s, "title": "Montage rétabli"}
                    for s in stale_mount_sigs})
    unseen = await _unseen_process(host_id, proc_sigs)
    await _resolve(host_id, unseen, host_name,
                   {s: {"family": "process", "signature": s,
                        "title": s.rsplit(".", 1)[0].replace("process.", "Processus : ", 1)}
                    for s in unseen}, family="process")
    backup_ok = sorted(backup_fresh - backup_sigs)
    await _resolve(host_id, backup_ok, host_name,
                   {s: {"family": "backup", "signature": s,
                        "title": "Sauvegarde revenue à l'heure"} for s in backup_ok},
                   family="backup")
    await _resolve_log_age(host_id)

    # 7. Score global : compte des constats actifs + état courant des
    #    montages et des sauvegardes, publié comme métrique health.score.
    try:
        rows = await fetch_all(
            "SELECT severity, family, count(*) AS n FROM health_findings "
            "WHERE host_id = :h AND resolved_at IS NULL GROUP BY severity, family",
            {"h": host_id},
        )
        critical = sum(r["n"] for r in rows
                       if r["severity"] == "critical" and r["family"] not in ("mount", "backup"))
        warnings = sum(r["n"] for r in rows
                       if r["severity"] == "warning" and r["family"] not in ("mount", "backup"))
        backup_issues = sum(r["n"] for r in rows if r["family"] == "backup")
        score = global_score(critical, warnings, len(mounts_ko), backup_issues)
    except Exception as exc:  # noqa: BLE001
        log.debug("Score santé (hôte %s) : %s", host_id, exc)
        return

    mh["score"] = score
    mh["updated"] = _iso(now)
    mh["log_seen"] = log_seen
    try:
        await execute(
            "UPDATE hosts SET meta = jsonb_set(meta, '{health}', CAST(:v AS jsonb)) "
            "WHERE id = :id",
            {"v": json.dumps(mh, default=str), "id": host_id},
        )
    except Exception as exc:  # noqa: BLE001
        log.warning("meta.health (hôte %s) : %s", host_id, exc)
    # La métrique part dans l'hypertable via le MetricWriter du poller
    # (préfixe « health. » déjà dans PERSISTED_PREFIXES).
    sample["health.score"] = float(score)


# ----------------------------------------------------- helpers de lecture (routes)
async def active_findings(host_id: int | None = None, family: str | None = None,
                          severity: str | None = None, limit: int = 200) -> list[dict]:
    """Constats actifs (non résolus), filtrables par hôte/famille/sévérité."""
    sql = ("SELECT f.*, h.name AS host_name FROM health_findings f "
           "LEFT JOIN hosts h ON h.id = f.host_id WHERE f.resolved_at IS NULL")
    params: dict[str, Any] = {"limit": max(1, min(int(limit or 200), 1000))}
    if host_id is not None:
        sql += " AND f.host_id = :host_id"
        params["host_id"] = host_id
    if family:
        sql += " AND f.family = :family"
        params["family"] = family
    if severity:
        sql += " AND f.severity = :severity"
        params["severity"] = severity
    sql += (" ORDER BY CASE f.severity WHEN 'critical' THEN 0 WHEN 'warning' THEN 1 "
            "ELSE 2 END, f.last_seen DESC LIMIT :limit")
    return await fetch_all(sql, params)


async def host_scores() -> list[dict]:
    """Score santé 0–100 par hôte (dernier calcul, depuis hosts.meta.health)."""
    return await fetch_all(
        "SELECT id AS host_id, name, status, "
        "(meta->'health'->>'score')::double precision AS score, "
        "meta->'health'->>'updated' AS updated "
        "FROM hosts WHERE meta ? 'health' AND enabled = true "
        "ORDER BY score ASC NULLS LAST")


async def mounts_snapshot(host_id: int) -> list[dict]:
    """Instantané des montages suivis (meta.health.mounts), par point."""
    row = await fetch_one(
        "SELECT meta->'health'->'mounts' AS mounts FROM hosts WHERE id = :id",
        {"id": host_id},
    )
    mounts = (row or {}).get("mounts") or {}
    if not isinstance(mounts, dict):
        return []
    return [dict(entry, mount=name) for name, entry in sorted(mounts.items())
            if isinstance(entry, dict)]


async def top_signatures(days: int = 7, host_id: int | None = None,
                         limit: int = 10) -> list[dict]:
    """Top signatures sur la période (7 j par défaut) — agrégation SQL."""
    params: dict[str, Any] = {"days": max(1, int(days or 7)),
                              "limit": max(1, min(int(limit or 10), 50))}
    sql = ("SELECT signature, family, "
           "max(CASE severity WHEN 'critical' THEN 3 WHEN 'warning' THEN 2 ELSE 1 END) "
           "AS sev_rank, sum(count) AS occurrences, count(*) AS lines, "
           "max(last_seen) AS last_seen "
           "FROM health_findings WHERE time > now() - make_interval(days => :days)")
    if host_id is not None:
        sql += " AND host_id = :host_id"
        params["host_id"] = host_id
    sql += " GROUP BY signature, family ORDER BY occurrences DESC LIMIT :limit"
    rows = await fetch_all(sql, params)
    for row in rows:
        row["severity"] = {3: "critical", 2: "warning"}.get(row.pop("sev_rank", 1), "info")
    return rows
