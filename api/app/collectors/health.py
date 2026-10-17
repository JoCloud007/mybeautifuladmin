"""Sonde de santé groupée : une seconde commande SSH par hôte Linux.

Là où PROBE traque les métriques vivantes (CPU, réseau, disques), HEALTH_PROBE
traque les signes de dégradation : lignes de journal en erreur, messages noyau
(OOM), montages réseau bloqués ou périmés, processus en D et zombies.

Tout est borné dans le temps : chaque test de montage passe sous `timeout`
(2–3 s) pour qu'un NFS moribond ne suspende jamais la collecte ; la commande
entière est elle-même plafonnée par le timeout SSH du poller (30 s).
"""
from __future__ import annotations

import re
import time
from datetime import datetime
from typing import Any

from .linux import split_sections

# Une seule commande = un seul aller-retour réseau par hôte et par passage.
# Sections délimitées par des marqueurs @@section, comme PROBE/SLOW_PROBE :
#   journal   : lignes systemd en erreur (priorité ≤ err) des dernières 24 h
#   dmesg     : dernières lignes du tampon noyau (iso, puis -T, puis brut)
#   mounts    : inventaire des montages réseau (nfs/cifs/sshfs/9p)
#   mountstat : test statfs() par montage, sous timeout 2 s
#   df_nfs    : capacités par montage, sous timeout 3 s
#   dstate    : processus en D et zombies (pid ppid wchan etimes stat comm)
#   oom       : événements « out of memory » du tampon noyau
#   staled    : lecture d'un répertoire par montage — détecte les ESTALE
HEALTH_PROBE = r"""
mba_t() { if command -v timeout >/dev/null 2>&1; then timeout "$@"; else shift; "$@"; fi; }
echo '@@journal'; journalctl -p err -n 60 --no-pager --since '24 hours ago' -o short-iso 2>/dev/null
echo '@@dmesg'
raw=''
if raw=$(dmesg --time-format iso 2>/dev/null) && [ -n "$raw" ]; then :
elif raw=$(dmesg -T 2>/dev/null) && [ -n "$raw" ]; then :
else raw=$(dmesg 2>/dev/null); fi
printf '%s\n' "$raw" | tail -n 40
echo '@@mounts'; awk '$3 ~ /^(nfs4?|cifs|fuse\.sshfs|9p)/ {print $2 "|" $3 "|" $1}' /proc/mounts 2>/dev/null
echo '@@mountstat'; awk '$3 ~ /^(nfs4?|cifs|fuse\.sshfs|9p)/ {print $2 "|" $3}' /proc/mounts 2>/dev/null | while IFS='|' read -r mnt fstype; do
  [ -n "$mnt" ] || continue
  mnt=$(printf '%s' "$mnt" | sed 's/\\040/ /g; s/\\011/\t/g')
  err=$(mba_t 2 stat -f -c '%T' "$mnt" 2>&1); st=$?
  if [ "$st" -eq 0 ]; then echo "$mnt|$fstype|OK|$err"
  else echo "$mnt|$fstype|KO|$(printf '%s' "$err" | tail -n 1)"; fi
done
echo '@@df_nfs'; awk '$3 ~ /^(nfs4?|cifs|fuse\.sshfs|9p)/ {print $2}' /proc/mounts 2>/dev/null | while IFS= read -r mnt; do
  [ -n "$mnt" ] || continue
  mnt=$(printf '%s' "$mnt" | sed 's/\\040/ /g; s/\\011/\t/g')
  out=$(mba_t 3 df -P -B1 "$mnt" 2>/dev/null | tail -n +2)
  if [ -n "$out" ]; then echo "$mnt|$out"; else echo "$mnt|ERR"; fi
done
echo '@@dstate'; ps -eo pid=,ppid=,wchan:30=,etimes=,stat=,comm= 2>/dev/null | awk '$5 ~ /^[DZ]/'
echo '@@oom'; printf '%s\n' "$raw" | grep -iE 'out of memory|oom-killer|oom_kill|killed process' | tail -n 20
echo '@@staled'; awk '$3 ~ /^(nfs4?|cifs|fuse\.sshfs|9p)/ {print $2}' /proc/mounts 2>/dev/null | while IFS= read -r mnt; do
  [ -n "$mnt" ] || continue
  mnt=$(printf '%s' "$mnt" | sed 's/\\040/ /g; s/\\011/\t/g')
  err=$(mba_t 2 ls -1 "$mnt" 2>&1); st=$?
  if [ "$st" -eq 0 ]; then echo "$mnt|OK|"
  else echo "$mnt|KO|$(printf '%s' "$err" | tail -n 1)"; fi
done
echo '@@end'
"""


# --------------------------------------------------------------------- parsing
_ISO_PREFIX = re.compile(
    r"^\[?\s*(?P<date>\d{4}-\d{2}-\d{2})[T ](?P<time>\d{2}:\d{2}:\d{2})"
    r"(?:[.,](?P<frac>\d+))?(?P<tz>[+-]\d{2}:?\d{2})?\]?\s*")
_DMESG_HUMAN = re.compile(
    r"^\[\s*(?P<when>[A-Z][a-z]{2}\s+[A-Z][a-z]{2}\s+\d{1,2}\s+\d{2}:\d{2}:\d{2}\s+\d{4})"
    r"\s*\]\s*(?P<msg>.*)$")
_DMESG_MONO = re.compile(r"^\[\s*(?P<when>\d+\.\d+)\s*\]\s*(?P<msg>.*)$")
_OOM_PID = re.compile(r"[Kk]illed process\s+(\d+)\s*\(([^)]+)\)")
_BADWORDS = re.compile(
    r"\b(error|failed|failure|critical|fatal|oom|timeout|reset|abort|corrupt)\b", re.I)


def _num(value: str, default: float = 0.0) -> float:
    try:
        return float(value)
    except (TypeError, ValueError):
        return default


def _split_ts(line: str) -> tuple[float | None, str]:
    """Extrait (epoch, message) d'une ligne journal/dmesg — au mieux.

    Formats reconnus : ISO 8601 (journalctl -o short-iso, dmesg --time-format
    iso), « humain » (dmesg -T, interprété dans le fuseau de l'API) et
    monotone (dmesg brut : message conservé, horodatage non convertible sans
    /proc/uptime). En cas d'échec : (None, ligne entière).
    """
    match = _ISO_PREFIX.match(line)
    if match:
        stamp = f"{match['date']}T{match['time']}"
        if match["frac"]:
            stamp += f".{match['frac'][:6]}"
        tz = match["tz"] or ""
        if len(tz) == 5:  # +0100 → +01:00 pour fromisoformat
            tz = f"{tz[:3]}:{tz[3:]}"
        try:
            return datetime.fromisoformat(stamp + tz).timestamp(), line[match.end():]
        except ValueError:
            return None, line
    match = _DMESG_HUMAN.match(line)
    if match:
        try:
            when = datetime.strptime(" ".join(match["when"].split()),
                                     "%a %b %d %H:%M:%S %Y")
            return when.timestamp(), match["msg"]
        except ValueError:
            return None, line
    match = _DMESG_MONO.match(line)
    if match:
        return None, match["msg"]
    return None, line


def _journal_line(line: str) -> dict[str, Any]:
    """journalctl -p err : chaque ligne est au moins de niveau « err »."""
    ts, message = _split_ts(line)
    return {"source": "journal", "level": "err", "ts": ts,
            "message": message.strip() or line.strip(), "raw": line.strip()}


def _dmesg_line(line: str) -> dict[str, Any]:
    """Le noyau n'expose pas de niveau : classification par mots-clés."""
    ts, message = _split_ts(line)
    message = message.strip() or line.strip()
    return {"source": "dmesg",
            "level": "warning" if _BADWORDS.search(message) else "info",
            "ts": ts, "message": message, "raw": line.strip()}


def _mounts(sec: dict[str, list[str]]) -> list[dict[str, Any]]:
    """Vivacité par montage réseau : OK / KO / STALE, capacité quand dispo.

    Le statut agrège trois tests : statfs() (mountstat), lecture du répertoire
    (staled) et df (df_nfs). STALE l'emporte (handle NFS périmé : problème
    précis), puis KO (test en échec/timeout), puis OK. Un montage listé mais
    jamais testé reste KO (« non testé ») : faute de preuve de vivacité, on
    présume l'indisponibilité.
    """
    mounts: dict[str, dict[str, Any]] = {}

    def entry(name: str) -> dict[str, Any]:
        return mounts.setdefault(name, {
            "mount": name, "fstype": None, "device": None, "status": "KO",
            "error": "non testé", "total": None, "used": None,
            "available": None, "percent": None,
        })

    # Inventaire brut (/proc/mounts) : montage|fstype|device
    for line in sec.get("mounts", []):
        name, fstype, device = (line.split("|") + ["", "", ""])[:3]
        name = name.strip()
        if not name:
            continue
        item = entry(name)
        item["fstype"] = fstype.strip() or None
        item["device"] = device.strip() or None

    # statfs() par montage : montage|fstype|OK|type  ou  montage|fstype|KO|erreur
    for line in sec.get("mountstat", []):
        parts = line.split("|", 3)
        if len(parts) < 4 or not parts[0].strip():
            continue
        item = entry(parts[0].strip())
        item["fstype"] = parts[1].strip() or item["fstype"]
        if parts[2].strip() == "OK":
            item["status"], item["error"] = "OK", None
        else:
            detail = parts[3].strip()
            item["status"] = "STALE" if "stale" in detail.lower() else "KO"
            item["error"] = detail

    # Lecture du répertoire : montage|OK|  ou  montage|KO|erreur
    for line in sec.get("staled", []):
        parts = line.split("|", 2)
        if len(parts) < 3 or not parts[0].strip():
            continue
        item = entry(parts[0].strip())
        if parts[1].strip() == "OK":
            # statfs() n'avait rien dit : la lecture prouve la vivacité.
            if item["error"] == "non testé":
                item["status"], item["error"] = "OK", None
        else:
            detail = parts[2].strip()
            if "stale" in detail.lower():
                item["status"], item["error"] = "STALE", detail
            elif item["status"] != "STALE":
                item["status"], item["error"] = "KO", detail

    # Capacités : montage|périphérique total utilisé dispo pct montage
    for line in sec.get("df_nfs", []):
        name, _, rest = line.partition("|")
        name = name.strip()
        # df -P termine par le point de montage ; on le retire quand il est
        # connu, sinon un chemin contenant des espaces décalerait les colonnes.
        stripped = rest.rstrip()
        if name and stripped.endswith(name):
            stripped = stripped[: -len(name)].rstrip()
        fields = stripped.split()
        item = mounts.get(name)
        # « ERR » ou ligne inexploitable : le statut reste porté par les tests.
        if item is None or len(fields) < 5:
            continue
        item["total"] = _num(fields[-4])
        item["used"] = _num(fields[-3])
        item["available"] = _num(fields[-2])
        item["percent"] = _num(fields[-1].rstrip("%"))

    return sorted(mounts.values(), key=lambda m: m["mount"])


def _processes(lines: list[str]) -> list[dict[str, Any]]:
    """ps -eo pid ppid wchan etimes stat comm, filtré côté distant sur D/Z."""
    procs: list[dict[str, Any]] = []
    for line in lines:
        parts = line.split(None, 5)
        if len(parts) < 6:
            continue
        try:
            procs.append({
                "pid": int(parts[0]), "ppid": int(parts[1]), "wchan": parts[2],
                "etimes": int(parts[3]), "stat": parts[4], "comm": parts[5].strip(),
            })
        except ValueError:
            continue
    return procs


def _oom_event(line: str) -> dict[str, Any]:
    """Une ligne OOM du noyau, avec pid/process quand le format le permet."""
    ts, message = _split_ts(line)
    match = _OOM_PID.search(line)
    return {
        "ts": ts,
        "message": (message or line).strip(),
        "pid": int(match.group(1)) if match else None,
        "process": match.group(2) if match else None,
    }


def parse(raw: str, now: float | None = None) -> dict[str, Any]:
    """Décodage de la sortie HEALTH_PROBE — pur : aucune I/O.

    `now` est injectable pour la testabilité (défaut : horloge courante).
    Renvoie : logs horodatés (journal + dmesg), vivacité par montage réseau
    (OK/KO/STALE), processus en D et zombies (pid/ppid/wchan/etimes/comm),
    événements OOM, plus les quatre compteurs plats que le poller persiste.
    """
    at = now if now is not None else time.time()
    sec = split_sections(raw)

    logs = [_journal_line(l) for l in sec.get("journal", []) if l.strip()]
    dmesg = [_dmesg_line(l) for l in sec.get("dmesg", []) if l.strip()]
    logs += dmesg

    procs = _processes(sec.get("dstate", []))
    d_state = [p for p in procs if p["stat"].startswith("D")]
    zombies = [p for p in procs if p["stat"].startswith("Z")]
    oom = [_oom_event(l) for l in sec.get("oom", []) if l.strip()]
    mounts = _mounts(sec)

    return {
        "ts": at,
        "logs": logs,
        "mounts": mounts,
        "d_state": d_state,
        "zombies": zombies,
        "oom": oom,
        "d_state_count": len(d_state),
        "zombie_count": len(zombies),
        "mount_stale_count": sum(1 for m in mounts if m["status"] == "STALE"),
        # Journal en erreur + lignes noyau classées « warning » : c'est le
        # volume d'erreurs récentes de la machine, pas un compteur cumulatif.
        "log_error_count": sum(1 for entry in logs if entry["level"] != "info"),
    }
