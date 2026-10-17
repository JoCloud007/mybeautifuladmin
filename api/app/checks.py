"""Moteur de checks façon Nagios.

Chaque check teste un point précis de santé (montage réseau, processus bloqués,
sauvegardes, journaux…) et produit un état OK / WARNING / CRITICAL / UNKNOWN.
Deux familles :

- **builtin** : fonctions Python (BUILTIN) qui utilisent le pool SSH ou les
  clients API existants (PBS, Proxmox, Synology, NUT). Seedées au démarrage,
  désactivables mais non éditables dans leur cœur.
- **custom** : une commande SSH de l'utilisateur. Convention Nagios :
  exit 0 = OK, 1 = WARNING, 2 = CRITICAL, autre = UNKNOWN. Les regex
  warn/crit sur la sortie priment sur le code retour quand elles matchent.

Une boucle asyncio exécute chaque check dû (interval_s propre), au plus 4
exécutions en vol, un résultat par (check, hôte). Notifications uniquement sur
transition d'état, acquittement d'une heure en mémoire.
"""
from __future__ import annotations

import asyncio
import contextlib
import json
import logging
import re
import time
from typing import Any, Awaitable, Callable

from .bus import bus
from .config import settings
from .db import execute, execute_many, fetch_all, fetch_one
from .ssh import SSHError, pool

log = logging.getLogger("mba.checks")

TICK = 5.0
MAX_IN_FLIGHT = 4
ACK_SECONDS = 3600.0

# Hôtes concernés par chaque check intégré, par kind. Empty set = tout le parc.
BUILTIN_HOST_KINDS: dict[str, tuple[str, ...]] = {
    "backup.pbs": ("pbs",),
    "backup.proxmox": ("proxmox",),
    "backup.synology": ("synology",),
    "ups.status": ("ups",),
    "cert.ssl": (),  # global : lit la table services, pas les hôtes
}


# ----------------------------------------------------------------- helpers SSH
async def _run(host: dict, command: str, timeout: float) -> tuple[int, str]:
    """Exécute une commande SSH et renvoie (exit, sortie). Hôte down → (125, msg)."""
    try:
        code, out, _err = await pool.run_status(host, command, timeout=timeout)
        return code, (out or "").strip()
    except SSHError as exc:
        return 125, f"injoignable : {exc}"
    except Exception as exc:  # noqa: BLE001
        return 125, f"erreur : {exc}"


# ----------------------------------------------------------- checks intégrés
async def check_mount_alive(host: dict, _params: dict) -> tuple[str, str]:
    """Montages réseau vivants : stat -f avec timeout court sur chaque NFS/CIFS/sshfs."""
    cmd = (
        "for m in $(findmnt -rn -o TARGET -t nfs,nfs4,cifs,fuse.sshfs 2>/dev/null); do "
        "if timeout 3 stat -f \"$m\" >/dev/null 2>&1; then echo \"OK $m\"; "
        "else echo \"KO $m\"; fi; done"
    )
    code, out = await _run(host, cmd, 30)
    if code == 125:
        return "unknown", out
    lines = [l for l in out.splitlines() if l.strip()]
    if not lines:
        return "ok", "aucun montage réseau"
    kos = [l[3:] for l in lines if l.startswith("KO ")]
    if kos:
        return "critical", f"montage(s) injoignable(s) : {', '.join(kos)}"
    return "ok", f"{len(lines)} montage(s) OK : {', '.join(l[3:] for l in lines)}"


async def check_process_dstate(host: dict, params: dict) -> tuple[str, str]:
    """Processus en D (>60 s) et zombies. Un D isolé est fréquent et bénin ;
    on alerte sur D persistent ou une meute de zombies."""
    zombie_threshold = int(params.get("zombies", 5))
    cmd = (
        "ps -eo stat=,etimes=,comm= | awk '$1 ~ /D/ && $2 > 60 {d++} "
        "$1 ~ /Z/ {z++} END {print d+0, z+0}'"
    )
    code, out = await _run(host, cmd, 15)
    if code == 125:
        return "unknown", out
    try:
        d_count, z_count = (int(x) for x in out.split()[:2])
    except (ValueError, IndexError):
        return "unknown", f"sortie inattendue : {out[:200]}"
    if d_count >= 3:
        return "critical", f"{d_count} processus bloqués en D (>60 s), {z_count} zombie(s)"
    if d_count >= 1 or z_count > zombie_threshold:
        return "warning", f"{d_count} processus en D, {z_count} zombie(s)"
    return "ok", "aucun processus bloqué"


async def check_service_failed(host: dict, _params: dict) -> tuple[str, str]:
    """Services systemd en état failed."""
    code, out = await _run(host, "systemctl list-units --type=service --state=failed --no-legend --no-pager | awk '{print $1}'", 15)
    if code == 125:
        return "unknown", out
    failed = [l.strip() for l in out.splitlines() if l.strip()]
    if failed:
        return "critical", f"services en échec : {', '.join(failed[:8])}"
    return "ok", "aucun service en échec"


async def check_journal_errors(host: dict, params: dict) -> tuple[str, str]:
    """Volume d'erreurs journal sur les 10 dernières minutes."""
    threshold = int(params.get("threshold", 20))
    cmd = "journalctl -p err --since '-10 min' --no-pager -q 2>/dev/null | wc -l"
    code, out = await _run(host, cmd, 20)
    if code == 125:
        return "unknown", out
    try:
        count = int(out.strip().splitlines()[-1])
    except (ValueError, IndexError):
        return "unknown", f"sortie inattendue : {out[:200]}"
    if count == 0:
        return "ok", "aucune erreur journal (10 min)"
    top_cmd = "journalctl -p err --since '-10 min' --no-pager -q -o cat 2>/dev/null | sort | uniq -c | sort -rn | head -3"
    _, top = await _run(host, top_cmd, 20)
    detail = " | ".join(l.strip() for l in top.splitlines() if l.strip())[:300]
    if count >= threshold:
        return "critical", f"{count} erreurs journal (10 min) — top : {detail}"
    return "warning", f"{count} erreurs journal (10 min) — top : {detail}"


async def check_disk_full(host: dict, params: dict) -> tuple[str, str]:
    """Espace disque : seuils warn/crit par point de montage."""
    warn_pct = float(params.get("warn", 80))
    crit_pct = float(params.get("crit", 90))
    cmd = "df -P -x tmpfs -x devtmpfs -x squashfs -x overlay | tail -n +2 | awk '{print $5, $6}'"
    code, out = await _run(host, cmd, 15)
    if code == 125:
        return "unknown", out
    worst, worst_mount = 0.0, ""
    for line in out.splitlines():
        parts = line.split()
        if len(parts) < 2 or not parts[0].endswith("%"):
            continue
        try:
            pct = float(parts[0][:-1])
        except ValueError:
            continue
        if pct > worst:
            worst, worst_mount = pct, parts[1]
    if worst >= crit_pct:
        return "critical", f"{worst_mount} à {worst:.0f} % (seuil critique {crit_pct:.0f} %)"
    if worst >= warn_pct:
        return "warning", f"{worst_mount} à {worst:.0f} % (seuil warning {warn_pct:.0f} %)"
    return "ok", f"remplissage max {worst:.0f} %"


async def check_backup_pbs(host: dict, _params: dict) -> tuple[str, str]:
    """Tâches PBS des dernières 24 h : toute tâche non OK est signalée (API PBS)."""
    from .collectors.pbs import PBSClient, client_for_host

    client: PBSClient = await client_for_host(host)
    try:
        tasks = await client.get("/nodes/localhost/tasks?limit=200")
    finally:
        await client.close()
    cutoff = time.time() - 86400
    failed, ok_count = [], 0
    for task in tasks or []:
        started = task.get("starttime")
        if not started or started < cutoff:
            continue
        status = (task.get("status") or "").upper()
        if status == "OK":
            ok_count += 1
        elif status and status != "RUNNING":
            failed.append(f"{task.get('id', '?')} → {status}")
    if failed:
        return "critical", f"{len(failed)} tâche(s) backup KO (24 h) : {', '.join(failed[:5])}"
    if ok_count == 0:
        return "warning", "aucune tâche backup terminée en 24 h"
    return "ok", f"{ok_count} tâche(s) backup OK (24 h)"


async def check_backup_proxmox(host: dict, _params: dict) -> tuple[str, str]:
    """Tâches vzdump des dernières 24 h via l'API Proxmox (tous les nœuds)."""
    from .collectors.proxmox import client_for_host

    client = await client_for_host(host)
    try:
        nodes = await client.get("/nodes")
        failed, ok_count = [], 0
        cutoff = time.time() - 86400
        for node in nodes or []:
            tasks = await client.get(f"/nodes/{node['node']}/tasks?limit=200")
            for task in tasks or []:
                if task.get("type") != "vzdump" or not task.get("starttime"):
                    continue
                if task["starttime"] < cutoff:
                    continue
                status = (task.get("status") or "").upper()
                if status == "OK":
                    ok_count += 1
                elif status and status != "RUNNING":
                    failed.append(f"{node['node']}:{task.get('id', '?')} → {status}")
    finally:
        await client.close()
    if failed:
        return "critical", f"{len(failed)} backup(s) KO (24 h) : {', '.join(failed[:5])}"
    if ok_count == 0:
        return "warning", "aucun backup terminé en 24 h"
    return "ok", f"{ok_count} backup(s) OK (24 h)"


async def check_backup_synology(host: dict, _params: dict) -> tuple[str, str]:
    """Tâches Hyper Backup / snapshot réplication via l'API DSM."""
    from .collectors.synology import client_for_host

    client = await client_for_host(host)
    out_lines: list[str] = []
    failed = 0
    try:
        available = await client.available_apis()
        for api_name in ("SYNO.Backup.Task", "SYNO.SDS.Backup.Task"):
            info = available.get(api_name)
            if not info:
                continue
            try:
                data = await client.call(api_name, "list", version=int(info.get("version") or 1),
                                         cgi=info.get("path", "entry.cgi"))
                tasks = (data or {}).get("tasks") or []
                for task in tasks:
                    state = str(task.get("last_state") or task.get("state") or "")
                    if state and state.lower() not in ("ok", "success", "unknown"):
                        failed += 1
                        out_lines.append(f"{task.get('name', '?')} → {state}")
                    else:
                        out_lines.append(f"{task.get('name', '?')} OK")
            except Exception:  # noqa: BLE001
                continue
    finally:
        with contextlib.suppress(Exception):
            await client.logout()
    if failed:
        return "critical", f"{failed} tâche(s) backup KO : {', '.join(out_lines[:5])}"
    if not any("OK" in l for l in out_lines):
        return "ok", "aucune tâche Hyper Backup détectée (ou toutes OK)"
    return "ok", f"tâches backup OK ({len(out_lines)})"


async def check_smart_health(host: dict, _params: dict) -> tuple[str, str]:
    """Santé SMART des disques physiques."""
    cmd = (
        "for d in $(lsblk -dn -o NAME 2>/dev/null | grep -vE '^(loop|ram|sr|zram|dm-)'); do "
        "h=$(smartctl -H /dev/$d 2>/dev/null | grep -ioE 'PASSED|OK|FAILED!|FAILED' | head -1); "
        "echo \"$d ${h:-?}\"; done"
    )
    code, out = await _run(host, cmd, 30)
    if code == 125:
        return "unknown", out
    disks = [l.strip() for l in out.splitlines() if l.strip()]
    if not disks:
        return "unknown", "smartctl indisponible ou aucun disque"
    bad = [l for l in disks if "FAILED" in l.upper()]
    unknown = [l for l in disks if l.endswith("?")]
    if bad:
        return "critical", f"disque(s) en échec : {', '.join(bad)}"
    if unknown:
        return "warning", f"santé indéterminée : {', '.join(unknown)}"
    return "ok", f"{len(disks)} disque(s) PASSED"


async def check_ups_status(host: dict, _params: dict) -> tuple[str, str]:
    """Onduleurs NUT : état ≠ OL ou charge élevée (lit le dernier sample du poller)."""
    from .bus import bus as _bus
    from .collectors.nut import worst_flag

    sample = _bus.latest(f"metrics.{host['id']}")
    devices = sample.get("devices") or []
    if not devices:
        return "unknown", "aucun onduleur dans le dernier relevé"
    bad = []
    for d in devices:
        state = (d.get("state") or "UNKNOWN").upper()
        if "OL" not in state.split():
            bad.append(f"{d.get('name', '?')} → {state}")
        elif isinstance(d.get("load"), (int, float)) and d["load"] > 80:
            bad.append(f"{d.get('name', '?')} → charge {d['load']:.0f} %")
    if bad:
        return "critical", f"onduleur en anomalie : {', '.join(bad)}"
    return "ok", f"{len(devices)} onduleur(s) sur secteur"


async def check_cert_ssl(_host: dict, _params: dict) -> tuple[str, str]:
    """Certificats SSL des services surveillés (table services, https uniquement)."""
    import datetime as dt
    import socket
    import ssl
    from urllib.parse import urlparse

    services = await fetch_all(
        "SELECT id, name, url FROM services WHERE enabled AND url LIKE 'https://%'"
    )
    if not services:
        return "ok", "aucun service HTTPS surveillé"

    def probe(hostname: str, port: int) -> str:
        """Retourne notAfter brut ; lève en cas d'échec connexion/TLS."""
        with socket.create_connection((hostname, port), timeout=5) as sock:
            with ssl.create_default_context().wrap_socket(sock, server_hostname=hostname) as peer:
                cert = peer.getpeercert() or {}
                after = cert.get("notAfter")
                return after if isinstance(after, str) else ""

    bad: list[str] = []
    soon: list[str] = []
    ok_count = 0
    loop = asyncio.get_running_loop()
    for svc in services:
        try:
            parsed = urlparse(svc["url"])
            hostname, port = parsed.hostname or "", parsed.port or 443
            not_after = await loop.run_in_executor(None, probe, hostname, port)
            expires = dt.datetime.strptime(not_after, "%b %d %H:%M:%S %Y %Z").replace(tzinfo=dt.timezone.utc)
            days = (expires - dt.datetime.now(dt.timezone.utc)).days
            if days <= 7:
                bad.append(f"{svc['name']} expire dans {days} j")
            elif days <= 21:
                soon.append(f"{svc['name']} expire dans {days} j")
            else:
                ok_count += 1
        except Exception as exc:  # noqa: BLE001
            soon.append(f"{svc['name']} : {str(exc)[:80]}")
    if bad:
        return "critical", "certificat(s) : " + ", ".join(bad)
    if soon:
        return "warning", "certificat(s) : " + ", ".join(soon)
    return "ok", f"{ok_count} certificat(s) valides"


BUILTIN: dict[str, dict[str, Any]] = {
    "mount.alive": {
        "name": "Montages réseau (NFS/CIFS) joignables",
        "family": "mount",
        "fn": check_mount_alive,
        "params": {},
    },
    "process.dstate": {
        "name": "Processus bloqués (D) et zombies",
        "family": "process",
        "fn": check_process_dstate,
        "params": {"zombies": 5},
    },
    "service.failed": {
        "name": "Services systemd en échec",
        "family": "service",
        "fn": check_service_failed,
        "params": {},
    },
    "journal.errors": {
        "name": "Erreurs journal (10 min)",
        "family": "log",
        "fn": check_journal_errors,
        "params": {"threshold": 20},
    },
    "disk.full": {
        "name": "Espace disque",
        "family": "disk",
        "fn": check_disk_full,
        "params": {"warn": 80, "crit": 90},
    },
    "backup.pbs": {
        "name": "Sauvegardes PBS (24 h)",
        "family": "backup",
        "fn": check_backup_pbs,
        "params": {},
    },
    "backup.proxmox": {
        "name": "Sauvegardes Proxmox vzdump (24 h)",
        "family": "backup",
        "fn": check_backup_proxmox,
        "params": {},
    },
    "backup.synology": {
        "name": "Sauvegardes Synology Hyper Backup",
        "family": "backup",
        "fn": check_backup_synology,
        "params": {},
    },
    "smart.health": {
        "name": "Santé SMART des disques",
        "family": "material",
        "fn": check_smart_health,
        "params": {},
    },
    "ups.status": {
        "name": "Onduleurs NUT",
        "family": "ups",
        "fn": check_ups_status,
        "params": {},
    },
    "cert.ssl": {
        "name": "Certificats SSL des services",
        "family": "network",
        "fn": check_cert_ssl,
        "params": {},
    },
}


async def seed_builtin_checks() -> None:
    """Insère/met à jour les checks intégrés. Jamais de suppression : un check
    désactivé par l'utilisateur reste désactivé (ON CONFLICT ne touche pas enabled)."""
    for key, spec in BUILTIN.items():
        await execute(
            """
            INSERT INTO checks (name, family, kind, builtin_key, command,
                                host_mode, interval_s, timeout_s, enabled)
            VALUES (:name, :family, 'builtin', :key, CAST(:params AS jsonb),
                    :host_mode, :interval, :timeout, true)
            ON CONFLICT (builtin_key) DO UPDATE SET
                name = EXCLUDED.name, family = EXCLUDED.family,
                command = EXCLUDED.command
            """,
            {
                "name": spec["name"],
                "family": spec["family"],
                "key": key,
                "params": json.dumps(spec["params"]),
                "host_mode": "hosts" if BUILTIN_HOST_KINDS.get(key) else "all",
                "interval": 300 if (spec["family"] in ("backup", "material", "network")) else 60,
                "timeout": 30,
            },
        )


# ------------------------------------------------------------------ exécution
def _classify(code: int, output: str, warn_re: re.Pattern | None,
              crit_re: re.Pattern | None) -> str:
    if crit_re and crit_re.search(output):
        return "critical"
    if warn_re and warn_re.search(output):
        return "warning"
    if code == 0:
        return "ok"
    if code == 1:
        return "warning"
    if code == 2:
        return "critical"
    return "unknown"


def _target_hosts(check: dict, all_hosts: list[dict]) -> list[dict]:
    builtin_kinds = BUILTIN_HOST_KINDS.get(check.get("builtin_key") or "")
    if builtin_kinds:
        return [h for h in all_hosts if h["kind"] in builtin_kinds]
    if (check.get("host_mode") or "all") == "hosts":
        ids = set(check.get("host_ids") or [])
        return [h for h in all_hosts if h["id"] in ids]
    return all_hosts


class CheckEngine:
    def __init__(self) -> None:
        self.task: asyncio.Task | None = None
        self.last_states: dict[tuple[int, str], dict] = {}
        self.ack_until: dict[tuple[int, str], float] = {}
        self.next_run: dict[int, float] = {}
        self._sem = asyncio.Semaphore(MAX_IN_FLIGHT)

    # ------------------------------------------------------------- lifecycle
    async def start(self) -> None:
        await seed_builtin_checks()
        rows = await fetch_all("SELECT id, interval_s FROM checks WHERE enabled")
        now = time.time()
        # Décalage initial pour ne pas tout exécuter à la même seconde.
        for index, row in enumerate(rows):
            self.next_run[row["id"]] = now + index * 1.5
        self.task = asyncio.create_task(self.run_loop(), name="check-engine")

    async def stop(self) -> None:
        if self.task:
            self.task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await self.task

    async def run_loop(self) -> None:
        while True:
            try:
                await self.tick()
            except Exception as exc:  # noqa: BLE001
                log.warning("Boucle checks : %s", exc)
            await asyncio.sleep(TICK)

    async def tick(self) -> None:
        checks = await fetch_all("SELECT * FROM checks WHERE enabled ORDER BY id")
        all_hosts = await fetch_all("SELECT * FROM hosts WHERE enabled ORDER BY id")
        now = time.time()
        due = [c for c in checks if self.next_run.get(c["id"], 0) <= now]
        if not due:
            return
        results = await asyncio.gather(
            *(self._run_check(c, _target_hosts(c, all_hosts)) for c in due)
        )
        rows: list[dict] = []
        for check, host_results in zip(due, results):
            interval = float(check.get("interval_s") or 60)
            self.next_run[check["id"]] = time.time() + interval
            for result in host_results:
                rows.append({"check_id": check["id"], **result})
        if rows:
            await execute_many(
                "INSERT INTO check_results (time, check_id, result_key, host_id, state, output, duration_ms) "
                "VALUES (now(), :check_id, :result_key, :host_id, :state, :output, :duration_ms)",
                rows,
            )

    # ------------------------------------------------------------ un check
    async def _run_check(self, check: dict, hosts: list[dict]) -> list[dict]:
        """Exécute un check sur toutes ses cibles et renvoie les résultats."""
        builtin_kinds = BUILTIN_HOST_KINDS.get(check.get("builtin_key") or "")
        if check.get("builtin_key") == "cert.ssl":
            targets: list[tuple[str, dict | None]] = [("all", None)]
        elif not hosts:
            return [{"result_key": "all", "host_id": None, "state": "unknown",
                     "output": "aucune cible (aucun hôte du type attendu)",
                     "duration_ms": 0.0}]
        elif check.get("kind") == "builtin":
            targets = [(f"host-{h['id']}", h) for h in hosts]
        else:
            targets = [(f"host-{h['id']}", h) for h in hosts]

        async def one(key: str, host: dict | None) -> dict:
            async with self._sem:
                started = time.perf_counter()
                state, output = await self._execute_one(check, host or {})
                duration = round((time.perf_counter() - started) * 1000, 1)
            return {"result_key": key, "host_id": (host or {}).get("id"),
                    "state": state, "output": output, "duration_ms": duration}

        results = await asyncio.gather(*(one(key, host) for key, host in targets))
        for result in results:
            await self._record(check, result)
        return list(results)

    async def _execute_one(self, check: dict, host: dict) -> tuple[str, str]:
        params: dict = {}
        if check.get("kind") == "builtin":
            spec = BUILTIN.get(check.get("builtin_key") or "")
            if not spec:
                return "unknown", "check intégré inconnu"
            try:
                params = json.loads(check.get("command") or "{}")
            except (TypeError, ValueError):
                params = {}
            params = {**spec["params"], **(params if isinstance(params, dict) else {})}
            try:
                return await spec["fn"](host, params)
            except Exception as exc:  # noqa: BLE001
                return "unknown", f"erreur du check : {str(exc)[:200]}"
        # ----- custom : commande SSH, convention Nagios
        command = check.get("command") or ""
        if not command:
            return "unknown", "aucune commande définie"
        timeout = float(check.get("timeout_s") or 10)
        warn_re = _safe_compile(check.get("warn_pattern"))
        crit_re = _safe_compile(check.get("crit_pattern"))
        code, out = await _run(host, command, timeout)
        return _classify(code, out, warn_re, crit_re), out[:2000] or "(sortie vide)"

    async def _record(self, check: dict, result: dict) -> None:
        key = (check["id"], result["result_key"])
        previous = self.last_states.get(key)
        self.last_states[key] = result
        if previous and previous["state"] == result["state"]:
            return
        bus.publish("check", {"check_id": check["id"], "name": check["name"],
                              "state": result["state"], "output": result["output"],
                              "host_id": result.get("host_id")})
        await self._notify_transition(check, result, previous)

    async def _notify_transition(self, check: dict, result: dict,
                                 previous: dict | None) -> None:
        """Notification sur transition, sauf check désactivé pour ça ou ack."""
        from . import notify

        if not check.get("notify"):
            return
        ack = self.ack_until.get((check["id"], result["result_key"]), 0)
        if time.time() < ack:
            return
        # On ne notifie pas les retours à la normale d'un état jamais signalé.
        became_bad = result["state"] in ("warning", "critical")
        was_bad = bool(previous and previous["state"] in ("warning", "critical"))
        if not became_bad and not was_bad:
            return
        state_label = {"warning": "AVERTISSEMENT", "critical": "CRITIQUE",
                       "ok": "résolu", "unknown": "indéterminé"}.get(result["state"], result["state"])
        host_name = ""
        if result.get("host_id"):
            row = await fetch_one("SELECT name FROM hosts WHERE id = :id", {"id": result["host_id"]})
            host_name = f"{row['name']} — " if row else ""
        await notify.dispatch(
            "check",
            f"[{state_label}] {check['name']} — {host_name}{result['output'][:80]}",
            notify.format_event(
                host_name.rstrip(" —") or None, result["state"],
                f"Check « {check['name']} » : {result['output'][:400]}",
                {"etat": result["state"]},
            ),
            dedupe_key=f"check:{check['id']}:{result['result_key']}",
        )

    # ------------------------------------------------------------ manuel
    async def run_now(self, check_id: int) -> list[dict]:
        check = await fetch_one("SELECT * FROM checks WHERE id = :id", {"id": check_id})
        if not check:
            raise ValueError("Check introuvable")
        all_hosts = await fetch_all("SELECT * FROM hosts WHERE enabled ORDER BY id")
        results = await self._run_check(check, _target_hosts(check, all_hosts))
        self.next_run[check_id] = time.time() + float(check.get("interval_s") or 60)
        rows = [{"check_id": check_id, **r} for r in results]
        await execute_many(
            "INSERT INTO check_results (time, check_id, result_key, host_id, state, output, duration_ms) "
            "VALUES (now(), :check_id, :result_key, :host_id, :state, :output, :duration_ms)",
            rows,
        )
        return rows


def _safe_compile(pattern: str | None) -> re.Pattern | None:
    if not pattern:
        return None
    try:
        return re.compile(pattern, re.IGNORECASE)
    except re.error:
        return None


engine = CheckEngine()
