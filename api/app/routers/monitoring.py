from __future__ import annotations

import re
import time
from typing import Any

from fastapi import APIRouter, Depends, HTTPException, Query, status

from ..bus import bus
from ..db import execute, fetch_all, fetch_one
from ..health import active_findings, host_scores, mounts_snapshot, top_signatures
from ..security import current_user

router = APIRouter(prefix="/monitoring", tags=["monitoring"])

RANGES = {"5m": 300, "15m": 900, "1h": 3600, "6h": 21600, "24h": 86400,
          "7d": 604800, "30d": 2592000}
METRIC_RE = re.compile(r"^[A-Za-z0-9._/\-]+$")

# Métriques proposées par défaut dans le sélecteur, avec leur unité.
CATALOG: list[dict[str, Any]] = [
    {"metric": "cpu.usage", "label": "Processeur", "unit": "%", "max": 100},
    {"metric": "mem.percent", "label": "Mémoire", "unit": "%", "max": 100},
    {"metric": "swap.percent", "label": "Swap", "unit": "%", "max": 100},
    {"metric": "disk.percent", "label": "Stockage", "unit": "%", "max": 100},
    {"metric": "load.1", "label": "Charge (1 min)", "unit": ""},
    {"metric": "net.rx", "label": "Réseau — réception", "unit": "B/s"},
    {"metric": "net.tx", "label": "Réseau — émission", "unit": "B/s"},
    {"metric": "disk.read", "label": "Disque — lecture", "unit": "B/s"},
    {"metric": "disk.write", "label": "Disque — écriture", "unit": "B/s"},
    {"metric": "temp.cpu", "label": "Température CPU", "unit": "°C"},
    {"metric": "gpu.busy", "label": "GPU — occupation", "unit": "%", "max": 100},
    {"metric": "gpu.vram_percent", "label": "GPU — VRAM", "unit": "%", "max": 100},
    {"metric": "power.total", "label": "Consommation", "unit": "W"},
    {"metric": "docker.containers.running", "label": "Conteneurs actifs", "unit": ""},
]


@router.get("/catalog")
async def catalog(user: dict = Depends(current_user)) -> dict:
    """Hôtes supervisés et métriques réellement disponibles pour chacun."""
    hosts = await fetch_all(
        "SELECT id, name, kind, status, coalesce(tags, '{}') AS tags "
        "FROM hosts WHERE enabled ORDER BY kind, name"
    )
    available = await fetch_all(
        """SELECT host_id, metric FROM metrics
           WHERE time > now() - interval '30 minutes'
           GROUP BY host_id, metric"""
    )
    by_host: dict[int, list[str]] = {}
    for row in available:
        by_host.setdefault(row["host_id"], []).append(row["metric"])

    known = {entry["metric"] for entry in CATALOG}
    extra = sorted({m for metrics in by_host.values() for m in metrics} - known)
    return {
        "hosts": [{**h, "metrics": sorted(by_host.get(h["id"], []))} for h in hosts],
        "catalog": CATALOG,
        "extra_metrics": extra,
        "ranges": list(RANGES),
    }


@router.get("/series")
async def series(
    hosts: str = Query(..., description="Identifiants d'hôtes séparés par des virgules"),
    metrics: str = Query(...),
    range_: str = Query("1h", alias="range"),
    points: int = Query(300, ge=10, le=2000),
    user: dict = Depends(current_user),
) -> dict:
    """Séries multi-hôtes alignées, pour superposer plusieurs machines."""
    host_ids = [int(h) for h in hosts.split(",") if h.strip().isdigit()]
    names = [m.strip() for m in metrics.split(",") if m.strip()]
    if not host_ids or not names:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "Hôtes et métriques requis")
    if any(not METRIC_RE.match(m) for m in names):
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "Nom de métrique invalide")
    window = RANGES.get(range_)
    if window is None:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, f"Plage inconnue : {range_}")

    bucket = max(1, window // points)
    source, time_col, value_col = (
        ("metrics_1m", "bucket", "avg_value") if window > 21600 else ("metrics", "time", "value")
    )
    rows = await fetch_all(
        f"""
        SELECT extract(epoch FROM time_bucket(make_interval(secs => :bucket), {time_col})) AS t,
               host_id, metric, avg({value_col}) AS v
        FROM {source}
        WHERE host_id = ANY(CAST(:hosts AS integer[]))
          AND metric = ANY(CAST(:names AS text[]))
          AND {time_col} > now() - make_interval(secs => :window)
        GROUP BY t, host_id, metric
        ORDER BY t
        """,
        {"bucket": bucket, "hosts": host_ids, "names": names, "window": window},
    )

    out: dict[str, list[list[float]]] = {}
    for row in rows:
        key = f"{row['host_id']}:{row['metric']}"
        out.setdefault(key, []).append([float(row["t"]), float(row["v"])])

    labels = {h["id"]: h["name"] for h in
              await fetch_all("SELECT id, name FROM hosts WHERE id = ANY(CAST(:ids AS integer[]))",
                              {"ids": host_ids})}
    return {"range": range_, "bucket": bucket, "series": out, "hosts": labels}


# Métriques dérivées : traçables, mais ce ne sont pas des sondes physiques.
AGGREGATES = {"fan.max", "fan.count", "temp.disks_max", "power.total"}


@router.get("/sensors")
async def sensors(user: dict = Depends(current_user)) -> dict:
    """Tous les capteurs thermiques, ventilateurs et puissances du parc."""
    live = bus.latest("metrics.")
    readings: list[dict[str, Any]] = []

    for sample in live.values():
        host_id, host_name = sample.get("_host_id"), sample.get("_name")
        if not host_id:
            continue
        for metric, value in sample.items():
            if not isinstance(value, (int, float)) or isinstance(value, bool):
                continue
            if metric in AGGREGATES:
                continue
            if metric.startswith("sensor."):
                kind = "temperature"
            elif metric.startswith("fan."):
                kind = "fan"
            elif metric.startswith("power."):
                kind = "power"
            else:
                continue
            name = metric.split(".", 1)[1]
            readings.append({
                "host_id": host_id,
                "host_name": host_name,
                "metric": metric,
                "name": name,
                "kind": kind,
                "value": float(value),
                "label": _pretty(name),
                "critical": kind == "temperature" and value >= 85,
                "warning": kind == "temperature" and 70 <= value < 85,
            })

    readings.sort(key=lambda r: (r["host_name"] or "", r["kind"], r["name"]))
    temps = [r for r in readings if r["kind"] == "temperature"]
    return {
        "readings": readings,
        "summary": {
            "sensors": len(readings),
            "temperatures": len(temps),
            "hottest": max(temps, key=lambda r: r["value"]) if temps else None,
            "critical": len([r for r in temps if r["critical"]]),
            "warning": len([r for r in temps if r["warning"]]),
            "fans": len([r for r in readings if r["kind"] == "fan"]),
            "power_total": round(sum(r["value"] for r in readings if r["kind"] == "power"), 1),
        },
    }


# Étiquettes lisibles pour les noms de capteurs bruts les plus courants.
PRETTY = {
    "x86_pkg_temp": "Package CPU",
    "acpitz": "Carte mère (ACPI)",
    "coretemp_temp1": "Cœur CPU 1",
    "k10temp_temp1": "CPU (Tctl)",
    "nvme_composite": "SSD NVMe",
    "total": "Total",
}


def _pretty(name: str) -> str:
    if name in PRETTY:
        return PRETTY[name]
    if name.startswith("disk_"):
        return f"Disque {name[5:].upper()}"
    if name.startswith("gpu"):
        return f"GPU {name[3:] or ''}".strip()
    if name.startswith("cpu"):
        return "Processeur"
    return name.replace("_", " ").capitalize()


# ===================================================================== santé
# Consultation et acquittement des constats du moteur d'analyse santé
# (api/app/health.py — table health_findings, hypertable TimescaleDB).
# Toutes les routes sont authentifiées comme le reste du routeur, et les
# requêtes sur health_findings sont bornées dans le temps (make_interval).

FAMILIES = ("log", "mount", "process", "backup")
SEVERITIES = ("critical", "warning", "info")


async def _hosts_health_meta(host_id: int | None = None) -> list[dict[str, Any]]:
    """Hôtes actifs portant un bloc meta.health (score, montages, backups…)."""
    sql = ("SELECT id AS host_id, name, status, meta->'health' AS health "
           "FROM hosts WHERE enabled")
    params: dict[str, Any] = {}
    if host_id:
        sql += " AND id = :id"
        params["id"] = host_id
    sql += " ORDER BY name"
    return [row for row in await fetch_all(sql, params)
            if isinstance(row.get("health"), dict)]


@router.get("/health")
async def health_overview(days: int = Query(7, ge=1, le=180),
                          user: dict = Depends(current_user)) -> dict:
    """Vue d'ensemble : score health.score par hôte, constats actifs groupés
    par famille, top signatures sur la période (7 j par défaut)."""
    scores = await host_scores()
    rows = await fetch_all(
        """SELECT family,
                  count(*) FILTER (WHERE severity = 'critical') AS critical,
                  count(*) FILTER (WHERE severity = 'warning') AS warning,
                  count(*) FILTER (WHERE severity = 'info') AS info,
                  count(*) AS total
           FROM health_findings
           WHERE resolved_at IS NULL
             AND last_seen > now() - make_interval(days => :days)
           GROUP BY family ORDER BY family""",
        {"days": days},
    )
    families = {r["family"]: {"critical": int(r["critical"]), "warning": int(r["warning"]),
                              "info": int(r["info"]), "total": int(r["total"])}
                for r in rows}
    known = [s["score"] for s in scores if s["score"] is not None]
    return {
        "hosts": scores,
        "families": families,
        "top_signatures": await top_signatures(days=days),
        "summary": {
            "hosts": len(scores),
            "hosts_scored": len(known),
            "worst_score": min(known) if known else None,
            "avg_score": round(sum(known) / len(known), 1) if known else None,
            "active_findings": sum(f["total"] for f in families.values()),
            "critical": sum(f["critical"] for f in families.values()),
            "warning": sum(f["warning"] for f in families.values()),
            "days": days,
        },
    }


@router.get("/health/findings")
async def health_findings_list(
    host: int | None = None,
    family: str | None = None,
    severity: str | None = None,
    active: bool = True,
    days: int = Query(7, ge=1, le=180),
    limit: int = Query(100, ge=1, le=500),
    offset: int = Query(0, ge=0),
    user: dict = Depends(current_user),
) -> dict:
    """Constats filtrables et paginés, du plus récent au plus ancien.

    active=true (défaut) : uniquement les constats non résolus ; active=false
    inclut l'historique résolu. `days` borne la recherche dans l'hypertable.
    """
    if family and family not in FAMILIES:
        raise HTTPException(status.HTTP_400_BAD_REQUEST,
                            f"Famille inconnue : {family} ({', '.join(FAMILIES)})")
    if severity and severity not in SEVERITIES:
        raise HTTPException(status.HTTP_400_BAD_REQUEST,
                            f"Sévérité inconnue : {severity} ({', '.join(SEVERITIES)})")
    clauses = ["f.time > now() - make_interval(days => :days)"]
    params: dict[str, Any] = {"days": days, "limit": limit, "offset": offset}
    if active:
        clauses.append("f.resolved_at IS NULL")
    if host:
        clauses.append("f.host_id = :host")
        params["host"] = host
    if family:
        clauses.append("f.family = :family")
        params["family"] = family
    if severity:
        clauses.append("f.severity = :severity")
        params["severity"] = severity
    where = " AND ".join(clauses)
    rows = await fetch_all(
        f"""SELECT f.*, h.name AS host_name
            FROM health_findings f LEFT JOIN hosts h ON h.id = f.host_id
            WHERE {where}
            ORDER BY f.last_seen DESC
            LIMIT :limit OFFSET :offset""",
        params,
    )
    params_count = {k: v for k, v in params.items() if k not in ("limit", "offset")}
    total = await fetch_one(f"SELECT count(*) AS n FROM health_findings f WHERE {where}",
                            params_count)
    return {"findings": rows, "total": int((total or {}).get("n") or 0),
            "limit": limit, "offset": offset}


@router.post("/health/findings/{finding_id}/ack")
async def ack_health_finding(finding_id: int,
                             user: dict = Depends(current_user)) -> dict:
    """Acquitte un constat : acknowledged_at est posé et le moteur de santé
    cesse de notifier ce constat tant qu'il reste ouvert (silence vérifié à
    chaque émission — _emit dans api/app/health.py)."""
    row = await fetch_one(
        "SELECT id, time, host_id, family, signature, title, acknowledged_at "
        "FROM health_findings WHERE id = :id ORDER BY time DESC LIMIT 1",
        {"id": finding_id},
    )
    if not row:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Constat introuvable")
    if row["acknowledged_at"] is None:
        await execute(
            "UPDATE health_findings SET acknowledged_at = now() "
            "WHERE id = :id AND time = :time",
            {"id": finding_id, "time": row["time"]},
        )
        from ..poller import log_event  # import paresseux (évite tout cycle)
        await log_event(row["host_id"], "info", "santé",
                        f"Constat acquitté par {user.get('username') or '?'} : {row['title']}",
                        {"signature": row["signature"], "family": row["family"]})
    updated = await fetch_one(
        "SELECT acknowledged_at FROM health_findings WHERE id = :id AND time = :time",
        {"id": finding_id, "time": row["time"]},
    )
    ack_at = (updated or {}).get("acknowledged_at")
    return {"id": finding_id, "acknowledged": ack_at is not None,
            "acknowledged_at": ack_at}


@router.get("/health/mounts")
async def health_mounts(host: int | None = None,
                        user: dict = Depends(current_user)) -> dict:
    """État et score glissant par montage réseau suivi (meta.health.mounts)."""
    hosts_out: list[dict[str, Any]] = []
    totals = {"mounts": 0, "ko": 0, "stale": 0}
    for row in await _hosts_health_meta(host):
        if host:
            # Helper dédié du moteur : même forme (entrée + clé « mount »).
            mounts = await mounts_snapshot(host)
        else:
            # Vue « tout le parc » : une seule requête au lieu de N.
            raw = row["health"].get("mounts") or {}
            if not isinstance(raw, dict):
                continue
            mounts = [dict(entry, mount=name) for name, entry in sorted(raw.items())
                      if isinstance(entry, dict)]
        if not mounts:
            continue
        ko = [m for m in mounts if m.get("status") != "OK"]
        scored = [m["score"] for m in mounts if isinstance(m.get("score"), (int, float))]
        totals["mounts"] += len(mounts)
        totals["ko"] += len(ko)
        totals["stale"] += len([m for m in ko if m.get("status") == "STALE"])
        hosts_out.append({
            "host_id": row["host_id"], "host_name": row["name"],
            "status": row["status"], "mounts": mounts,
            "summary": {"mounts": len(mounts), "ko": len(ko),
                        "worst_score": min(scored) if scored else None},
        })
    return {"hosts": hosts_out, "summary": totals}


@router.get("/health/processes")
async def health_processes(host: int | None = None,
                           user: dict = Depends(current_user)) -> dict:
    """Suspects process au dernier passage de sonde (D, zombies) + constats actifs.

    Le détail pid/wchan/etimes vient du sample publié sur le bus par la sonde
    groupée (collectors/health.py) ; les constats persistés complètent la
    picture (stall, freeze, zombies anormaux).
    """
    findings = await active_findings(host_id=host, family="process", limit=200)
    # Pics 24 h depuis l'hypertable (compteurs plats persistés par la sonde,
    # préfixe « health. ») : distingue un suspect passager d'un problème installé.
    peaks_rows = await fetch_all(
        """SELECT host_id,
                  max(value) FILTER (WHERE metric = 'health.d_state_count') AS d_peak,
                  max(value) FILTER (WHERE metric = 'health.zombie_count') AS z_peak
           FROM metrics
           WHERE metric IN ('health.d_state_count', 'health.zombie_count')
             AND time > now() - make_interval(secs => :window)
           GROUP BY host_id""",
        {"window": 86400},
    )
    peaks = {r["host_id"]: r for r in peaks_rows}
    hosts_out: list[dict[str, Any]] = []
    d_total = z_total = 0
    for _, sample in sorted(bus.latest("metrics.").items()):
        host_id = sample.get("_host_id")
        if not host_id or (host and host_id != host):
            continue
        health = sample.get("health") if isinstance(sample.get("health"), dict) else {}
        d_state = health.get("d_state") or []
        zombies = health.get("zombies") or []
        if not isinstance(d_state, list):
            d_state = []
        if not isinstance(zombies, list):
            zombies = []
        if not d_state and not zombies:
            continue
        d_total += len(d_state)
        z_total += len(zombies)
        peak = peaks.get(host_id) or {}
        hosts_out.append({
            "host_id": host_id, "host_name": sample.get("_name"),
            "sampled": sample.get("_ts"),
            "d_state": d_state, "zombies": zombies,
            "d_state_count": int(sample.get("health.d_state_count") or len(d_state)),
            "zombie_count": int(sample.get("health.zombie_count") or len(zombies)),
            "d_state_peak_24h": peak.get("d_peak"),
            "zombie_peak_24h": peak.get("z_peak"),
        })
    return {
        "hosts": hosts_out,
        "findings": findings,
        "summary": {"d_state": d_total, "zombies": z_total,
                    "hosts_with_suspects": len(hosts_out),
                    "findings": len(findings)},
    }


@router.get("/health/backups")
async def health_backups(host: int | None = None,
                         user: dict = Depends(current_user)) -> dict:
    """Chaîne de sauvegarde par hôte : dernier succès connu par tâche
    (meta.health.backups_state), RPO applicable et constats actifs."""
    findings = await active_findings(host_id=host, family="backup", limit=200)
    by_host: dict[int, list[dict[str, Any]]] = {}
    for finding in findings:
        by_host.setdefault(finding["host_id"], []).append(finding)
    now = time.time()
    hosts_out: list[dict[str, Any]] = []
    totals = {"tasks": 0, "failed": 0, "late": 0, "ok": 0, "unknown": 0}
    for row in await _hosts_health_meta(host):
        health = row["health"]
        state = health.get("backups_state") or {}
        host_findings = by_host.get(row["host_id"], [])
        if not isinstance(state, dict) or not state:
            if not host_findings:
                continue  # aucune matière sauvegarde pour cet hôte
            state = {}
        rpo = float(health.get("rpo_hours") or 24.0)
        sigs = {f["signature"] for f in host_findings}
        tasks: list[dict[str, Any]] = []
        for key, entry in sorted(state.items()):
            if not isinstance(entry, dict):
                continue
            last_ok = entry.get("last_success")
            try:
                last_ok = float(last_ok) if last_ok else None
            except (TypeError, ValueError):
                last_ok = None
            age = (now - last_ok) / 3600.0 if last_ok else None
            if f"backup.{key}.failed" in sigs:
                task_status = "failed"
            elif f"backup.{key}.late" in sigs or f"backup.{key}.never" in sigs:
                task_status = "late"
            elif last_ok and age is not None and age <= rpo:
                task_status = "ok"
            else:
                task_status = "late" if last_ok else "unknown"
            tasks.append({
                "key": key, "label": entry.get("label") or key,
                "source": entry.get("source"), "last_success": last_ok,
                "age_hours": round(age, 1) if age is not None else None,
                "rpo_hours": rpo, "status": task_status,
            })
            totals["tasks"] += 1
            totals[task_status if task_status in totals else "unknown"] += 1
        counts = {s: len([t for t in tasks if t["status"] == s])
                  for s in ("failed", "late", "ok", "unknown")}
        hosts_out.append({
            "host_id": row["host_id"], "host_name": row["name"],
            "status": row["status"], "rpo_hours": rpo,
            "tasks": tasks, "findings": host_findings, "summary": counts,
        })
    return {"hosts": hosts_out, "findings": findings, "summary": totals}


@router.get("/health/logs")
async def health_logs(host: int | None = None, q: str | None = None,
                      since: str | None = None,
                      limit: int = Query(300, ge=1, le=2000),
                      user: dict = Depends(current_user)) -> dict:
    """Extraits de journal collectés par la dernière sonde de santé.

    Source : sample « health.logs » publié sur le bus à chaque passage de la
    sonde groupée (journalctl -p err + dmesg, 24 h côté distant). q filtre le
    texte (message + ligne brute) ; since accepte un epoch (s ou ms) ou une
    plage du catalogue (5m…30d).
    """
    cutoff: float | None = None
    if since:
        if since in RANGES:
            cutoff = time.time() - RANGES[since]
        else:
            try:
                value = float(since)
            except ValueError:
                raise HTTPException(
                    status.HTTP_400_BAD_REQUEST,
                    f"since invalide : {since} (epoch en secondes ou plage type 24h)")
            cutoff = value / 1000.0 if value > 1e12 else value
    needle = (q or "").strip().lower()
    logs: list[dict[str, Any]] = []
    for _, sample in sorted(bus.latest("metrics.").items()):
        host_id = sample.get("_host_id")
        if not host_id or (host and host_id != host):
            continue
        health = sample.get("health") if isinstance(sample.get("health"), dict) else {}
        entries = health.get("logs") or []
        if not isinstance(entries, list):
            continue
        for entry in entries:
            if not isinstance(entry, dict):
                continue
            try:
                ts = float(entry.get("ts")) if entry.get("ts") else None
            except (TypeError, ValueError):
                ts = None
            if cutoff is not None and ts is not None and ts < cutoff:
                continue
            if needle and needle not in str(entry.get("message") or "").lower() \
                    and needle not in str(entry.get("raw") or "").lower():
                continue
            logs.append({**entry, "host_id": host_id,
                         "host_name": sample.get("_name"), "ts": ts})
    # Les plus récents d'abord ; les lignes sans horodatage convertible
    # (dmesg monotone) ferment la liste.
    logs.sort(key=lambda item: (item["ts"] is None, -(item["ts"] or 0.0)))
    return {"logs": logs[:limit], "total": len(logs),
            "since": cutoff, "generated": time.time()}
