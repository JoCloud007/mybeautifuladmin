"""Onduleurs (NUT) — vue de synthèse en lecture seule.

Sur le modèle de l'overview Home Assistant (routers/home.py) : on liste les
hôtes kind='ups' et on joint le dernier sample publié par le poller sur le
topic « metrics.<id> » (bus.latest). Le sample porte les métriques ups.*,
l'inventaire devices[] et info (état global, nombre d'onduleurs) produits par
le collecteur NUT (collectors/nut.py).

Endpoint strictement lecture seule : aucun état n'est muté, aucune action
n'est envoyée à l'onduleur.
"""
from __future__ import annotations

import time
from typing import Any

from fastapi import APIRouter, Depends

from ..bus import bus
from ..collectors.nut import global_state
from ..db import fetch_all
from ..poller import supervisor
from ..security import current_user

router = APIRouter(prefix="/ups", tags=["onduleurs"])

# Intervalle de collecte par défaut d'un hôte UPS (posé par le poller via
# merge_meta quand meta.poll_interval est absent) : le sample est considéré
# frais tant qu'il n'a pas trois cycles de retard.
DEFAULT_POLL_INTERVAL = 60


@router.get("/overview")
async def overview(user: dict = Depends(current_user)) -> dict:
    """Dernier état connu de chaque serveur NUT suivi : devices, métriques, collecte."""
    hosts = await fetch_all("SELECT * FROM hosts WHERE kind = 'ups' ORDER BY name")
    live = bus.latest("metrics.")
    out = []
    for host in hosts:
        sample = live.get(f"metrics.{host['id']}", {})
        devices = sample.get("devices", [])
        out.append({
            **host,
            "devices": devices,
            "info": sample.get("info", {}),
            "live": {k: v for k, v in sample.items()
                     if isinstance(v, (int, float)) and not isinstance(v, bool)},
            "collect": _collect_state(host, sample),
        })
    return {"ups": out, "summary": _summary(out)}


def _collect_state(host: dict, sample: dict[str, Any]) -> dict:
    """État de collecte : fraîcheur du sample, santé du worker, dernière erreur.

    Tout est lu (ligne hosts tenue à jour par le poller, worker du Supervisor,
    horodatage du sample) — rien n'est écrit.
    """
    ts = sample.get("_ts")
    age = round(time.time() - ts, 1) if isinstance(ts, (int, float)) else None
    interval = float((host.get("meta") or {}).get("poll_interval")
                     or DEFAULT_POLL_INTERVAL)
    worker = supervisor.workers.get(host["id"])
    return {
        "status": host.get("status"),
        "last_seen": host.get("last_seen"),
        "last_error": host.get("last_error"),
        "sample_age_s": age,
        "fresh": age is not None and age <= interval * 3,
        "poll_interval": interval,
        "fail_streak": getattr(worker, "fail_streak", None),
        "polling": bool(worker and worker.task and not worker.task.done()),
    }


def _summary(hosts: list[dict]) -> dict:
    devices = [d for h in hosts for d in (h.get("devices") or [])]
    states: dict[str, int] = {}
    for device in devices:
        state = device.get("state") or "UNKNOWN"
        states[state] = states.get(state, 0) + 1
    loads = [d["load"] for d in devices if isinstance(d.get("load"), (int, float))]
    charges = [d["charge"] for d in devices if isinstance(d.get("charge"), (int, float))]
    return {
        "hosts_total": len(hosts),
        "hosts_online": len([h for h in hosts if h.get("status") == "online"]),
        "hosts_offline": len([h for h in hosts if h.get("status") == "offline"]),
        "devices": len(devices),
        "states": states,
        "worst_state": global_state([d.get("status") or "" for d in devices]) if devices else "UNKNOWN",
        "load_avg": round(sum(loads) / len(loads), 1) if loads else None,
        "charge_avg": round(sum(charges) / len(charges), 1) if charges else None,
    }
