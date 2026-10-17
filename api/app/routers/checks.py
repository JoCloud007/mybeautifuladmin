"""API des checks (façon Nagios) : liste, CRUD custom, exécution, historique."""
from __future__ import annotations

import re
from typing import Any

from fastapi import APIRouter, Depends, HTTPException, Query, status

from ..checks import ACK_SECONDS, engine
from ..db import execute, fetch_all, fetch_one
from ..security import current_user

router = APIRouter(prefix="/checks", tags=["checks"])

STATE_ORDER = {"critical": 0, "warning": 1, "unknown": 2, "ok": 3}
CHECK_RE = re.compile(r"^[A-Za-z0-9._/\- +=:()\[\]{}$|&<>\"',*?#!~-]{1,1000}$")


def _int_field(payload: dict, field: str, low: int, high: int) -> int | None:
    """Convertit et borne un champ entier optionnel ; 400 sur non numérique."""
    raw = payload.get(field)
    if raw is None:
        return None
    if isinstance(raw, bool) or (isinstance(raw, float) and not raw.is_integer()):
        raise HTTPException(status.HTTP_400_BAD_REQUEST, f"{field} doit être un entier")
    try:
        value = int(raw)
    except (TypeError, ValueError):
        raise HTTPException(status.HTTP_400_BAD_REQUEST, f"{field} doit être un entier")
    if not low <= value <= high:
        raise HTTPException(status.HTTP_400_BAD_REQUEST,
                            f"{field} : {low} à {high}")
    return value


def _validate_custom(payload: dict, partial: bool = False,
                     existing: dict | None = None) -> None:
    if (_v := _int_field(payload, "interval_s", 10, 3600)) is not None:
        payload["interval_s"] = _v
    if (_v := _int_field(payload, "timeout_s", 1, 60)) is not None:
        payload["timeout_s"] = _v
    command = payload.get("command")
    if not partial and (command is None or not str(command).strip()):
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "Commande requise")
    if command is not None:
        command = str(command)
        if not command.strip():
            raise HTTPException(status.HTTP_400_BAD_REQUEST, "Commande requise")
        if "\n" in command or not CHECK_RE.match(command):
            raise HTTPException(status.HTTP_400_BAD_REQUEST, "Commande invalide (une seule ligne)")
    for field in ("warn_pattern", "crit_pattern"):
        pattern = payload.get(field)
        if pattern:
            try:
                re.compile(pattern)
            except re.error as exc:
                raise HTTPException(status.HTTP_400_BAD_REQUEST,
                                    f"Regex « {field} » invalide : {exc}")
    mode = payload.get("host_mode")
    if mode is not None and mode not in ("all", "hosts"):
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "host_mode : all | hosts")
    ids = payload.get("host_ids")
    # Mode effectif : celui du payload, sinon celui de la ligne existante (PATCH).
    effective_mode = mode or (existing.get("host_mode") if partial and existing else None)
    effective_ids = ids if ids is not None else (existing.get("host_ids") if partial and existing else None)
    if effective_mode == "hosts" and not effective_ids:
        raise HTTPException(status.HTTP_400_BAD_REQUEST,
                            "host_mode=hosts exige au moins un hôte")


@router.get("")
async def list_checks(user: dict = Depends(current_user)) -> dict:
    """Tous les checks, leur dernier état par cible et le résumé Nagios."""
    checks = await fetch_all("SELECT * FROM checks ORDER BY kind, family, name")
    latest = await fetch_all("""
        SELECT DISTINCT ON (check_id, result_key)
               check_id, result_key, host_id, state, output, duration_ms, time
        FROM check_results
        WHERE time > now() - interval '2 days'
        ORDER BY check_id, result_key, time DESC
    """)
    hosts = {h["id"]: h["name"] for h in await fetch_all("SELECT id, name FROM hosts")}

    by_check: dict[int, list[dict]] = {}
    counts = {"ok": 0, "warning": 0, "critical": 0, "unknown": 0}
    for row in latest:
        by_check.setdefault(row["check_id"], []).append(row)
        counts[row["state"]] = counts.get(row["state"], 0) + 1

    out = []
    for check in checks:
        results = sorted(by_check.get(check["id"], []),
                         key=lambda r: STATE_ORDER.get(r["state"], 9))
        # L'état du check = le pire de ses résultats.
        check_state = results[0]["state"] if results else "unknown"
        out.append({
            **check,
            "state": check_state,
            "results": [{
                "result_key": r["result_key"],
                "host_id": r["host_id"],
                "host_name": hosts.get(r["host_id"]) if r["host_id"] else None,
                "state": r["state"],
                "output": r["output"],
                "duration_ms": r["duration_ms"],
                "time": r["time"],
            } for r in results],
        })
    out.sort(key=lambda c: (STATE_ORDER.get(c["state"], 9), c["name"]))
    return {"checks": out, "summary": counts}


@router.post("", status_code=status.HTTP_201_CREATED)
async def create_check(payload: dict, user: dict = Depends(current_user)) -> dict:
    _validate_custom(payload)
    if not (payload.get("name") or "").strip():
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "Nom requis")
    row = await fetch_one(
        """
        INSERT INTO checks (name, family, kind, command, host_mode, host_ids,
                            interval_s, timeout_s, warn_pattern, crit_pattern, notify)
        VALUES (:name, 'custom', 'custom', :command, :host_mode,
                CAST(:host_ids AS integer[]), :interval_s, :timeout_s,
                :warn_pattern, :crit_pattern, :notify)
        RETURNING id
        """,
        {
            "name": payload["name"].strip(),
            "command": payload["command"],
            "host_mode": payload.get("host_mode") or "all",
            "host_ids": payload.get("host_ids") or [],
            "interval_s": payload.get("interval_s") or 60,
            "timeout_s": payload.get("timeout_s") or 10,
            "warn_pattern": payload.get("warn_pattern") or None,
            "crit_pattern": payload.get("crit_pattern") or None,
            "notify": bool(payload.get("notify", True)),
        },
    )
    check_id = int(row["id"]) if row else 0
    engine.next_run[check_id] = 0.0  # exécution au prochain tick
    return {"id": check_id}


@router.patch("/{check_id}")
async def update_check(check_id: int, payload: dict,
                       user: dict = Depends(current_user)) -> dict:
    check = await fetch_one("SELECT * FROM checks WHERE id = :id", {"id": check_id})
    if not check:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Check introuvable")
    if check["kind"] == "builtin":
        # Un intégré : enabled, intervalle, paramètres (command=JSON), patterns.
        # interval/timeout passent par la même validation bornée que les customs ;
        # la valeur validée (coercée en int) est réassignée pour les paramètres SQL.
        if (_v := _int_field(payload, "interval_s", 10, 3600)) is not None:
            payload["interval_s"] = _v
        if (_v := _int_field(payload, "timeout_s", 1, 60)) is not None:
            payload["timeout_s"] = _v
        allowed = {k: v for k, v in payload.items()
                   if k in ("enabled", "interval_s", "notify", "command")}
        if "command" in allowed and allowed["command"] is not None:
            try:
                import json

                json.loads(allowed["command"])
            except (TypeError, ValueError) as exc:
                raise HTTPException(status.HTTP_400_BAD_REQUEST,
                                    f"Paramètres invalides (JSON attendu) : {exc}")
    else:
        # `existing` : le mode/ids effectifs sont validés contre la ligne courante
        # (un PATCH qui change un seul des deux champs ne peut pas créer un check
        # sans cible).
        _validate_custom(payload, partial=True, existing=check)
        allowed = {k: v for k, v in payload.items()
                   if k in ("name", "command", "host_mode", "host_ids", "interval_s",
                            "timeout_s", "warn_pattern", "crit_pattern", "notify", "enabled")}
    if not allowed:
        return {"id": check_id}
    sets = ", ".join(f"{key} = :{key}" for key in allowed)
    params: dict[str, Any] = {**allowed, "id": check_id}
    if "host_ids" in params:
        params["host_ids"] = params["host_ids"] or []
    # Colonnes en texte → casts explicites.
    if "host_ids" in allowed:
        sets = sets.replace("host_ids = :host_ids", "host_ids = CAST(:host_ids AS integer[])")
    await execute(f"UPDATE checks SET {sets} WHERE id = :id", params)
    if allowed.get("interval_s") is not None:
        engine.next_run[check_id] = 0.0
    return {"id": check_id}


@router.delete("/{check_id}")
async def delete_check(check_id: int, user: dict = Depends(current_user)) -> dict:
    check = await fetch_one("SELECT kind FROM checks WHERE id = :id", {"id": check_id})
    if not check:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Check introuvable")
    if check["kind"] == "builtin":
        raise HTTPException(status.HTTP_400_BAD_REQUEST,
                            "Un check intégré se désactive, il ne se supprime pas")
    await execute("DELETE FROM checks WHERE id = :id", {"id": check_id})
    return {"deleted": check_id}


@router.post("/{check_id}/run")
async def run_check(check_id: int, user: dict = Depends(current_user)) -> dict:
    try:
        results = await engine.run_now(check_id)
    except ValueError as exc:
        raise HTTPException(status.HTTP_404_NOT_FOUND, str(exc))
    return {"results": results}


@router.get("/{check_id}/history")
async def check_history(check_id: int, range_: str = Query("24h", alias="range"),
                        user: dict = Depends(current_user)) -> dict:
    ranges = {"1h": 3600, "6h": 21600, "24h": 86400, "7d": 604800, "30d": 2592000}
    window = ranges.get(range_)
    if window is None:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, f"Plage inconnue : {range_}")
    rows = await fetch_all(
        """
        SELECT extract(epoch FROM time) AS t, result_key, state,
               coalesce(duration_ms, 0) AS duration_ms
        FROM check_results
        WHERE check_id = :id AND time > now() - make_interval(secs => :w)
        ORDER BY time
        """,
        {"id": check_id, "w": window},
    )
    return {"range": range_, "history": rows}


@router.post("/{check_id}/ack")
async def ack_check(check_id: int, payload: dict | None = None,
                    user: dict = Depends(current_user)) -> dict:
    check = await fetch_one("SELECT id FROM checks WHERE id = :id", {"id": check_id})
    if not check:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Check introuvable")
    result_key = (payload or {}).get("result_key")
    hours = float((payload or {}).get("hours") or (ACK_SECONDS / 3600))
    if result_key:
        engine.ack_until[(check_id, result_key)] = engine.ack_until.get(
            (check_id, result_key), 0) + hours * 3600
        return {"acked": result_key, "hours": hours}
    # Sans cible : on acquitte toutes les cibles actives du check.
    for (cid, key) in list(engine.last_states):
        if cid == check_id:
            engine.ack_until[(cid, key)] = max(engine.ack_until.get((cid, key), 0),
                                               __import__("time").time() + hours * 3600)
    return {"acked": "all", "hours": hours}


@router.post("/preview")
async def preview_check(payload: dict, user: dict = Depends(current_user)) -> dict:
    """Exécution test d'une commande SSH sans sauvegarder le check."""
    from ..checks import _classify, _run
    from ..db import fetch_one as _f1

    command = (payload.get("command") or "").strip()
    if not command or "\n" in command:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "Commande requise (une ligne)")
    _validate_custom({"command": command, "timeout_s": payload.get("timeout_s")})
    host_id = payload.get("host_id")
    host = await _f1("SELECT * FROM hosts WHERE id = :id", {"id": host_id}) if host_id else None
    if not host:
        host = (await fetch_all("SELECT * FROM hosts WHERE enabled ORDER BY id LIMIT 1"))[0]
    code, out = await _run(host, command, float(payload.get("timeout_s") or 10))
    warn_re = re.compile(payload["warn_pattern"], re.IGNORECASE) if payload.get("warn_pattern") else None
    crit_re = re.compile(payload["crit_pattern"], re.IGNORECASE) if payload.get("crit_pattern") else None
    return {"exit_code": code, "output": out[:2000],
            "state": _classify(code, out, warn_re, crit_re)}
