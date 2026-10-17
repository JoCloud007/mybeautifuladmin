"""Router API Ubiquiti UniFi."""
from __future__ import annotations

from typing import Any

from fastapi import APIRouter, Depends, HTTPException, status

from ..bus import bus
from ..collectors.ubiquiti import UbiquitiError, client_for_host
from ..db import fetch_one
from ..security import current_user

router = APIRouter(prefix="/ubiquiti", tags=["ubiquiti"])


async def _require_ubiquiti_host(host_id: int) -> dict:
    host = await fetch_one("SELECT * FROM hosts WHERE id = :id", {"id": host_id})
    if not host:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Hôte introuvable")
    if host["kind"] != "ubiquiti":
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "Cet hôte n'est pas un contrôleur UniFi")
    return host


@router.get("/{host_id}/devices")
async def list_devices(host_id: int, user: dict = Depends(current_user)) -> dict:
    host = await _require_ubiquiti_host(host_id)
    client = await client_for_host(host)
    try:
        snap = await client.snapshot()
    except UbiquitiError as exc:
        raise HTTPException(status.HTTP_502_BAD_GATEWAY, str(exc)) from exc
    finally:
        await client.close()

    live = bus.latest(f"metrics.{host_id}").get(f"metrics.{host_id}", {})
    for dev in snap.get("devices") or []:
        did = dev.get("id", "")
        dev["live_cpu"] = live.get(f"ubiquiti.device.{did}.cpu")
        dev["live_mem"] = live.get(f"ubiquiti.device.{did}.mem")
        dev["live_clients"] = live.get(f"ubiquiti.device.{did}.clients")
        dev["live_score"] = live.get(f"ubiquiti.device.{did}.score")

    return {
        "devices": snap.get("devices", []),
        "info": snap.get("info", {}),
        "errors": snap.get("errors", []),
    }


@router.get("/{host_id}/clients")
async def list_clients(host_id: int, user: dict = Depends(current_user)) -> dict:
    host = await _require_ubiquiti_host(host_id)
    client = await client_for_host(host)
    try:
        data = await client.call("/proxy/network/api/s/default/stat/sta") or []
    except UbiquitiError as exc:
        raise HTTPException(status.HTTP_502_BAD_GATEWAY, str(exc)) from exc
    finally:
        await client.close()

    clients = []
    for c in data:
        clients.append({
            "mac": c.get("mac"),
            "name": c.get("name") or c.get("hostname") or c.get("mac"),
            "ip": c.get("ip"),
            "device": c.get("ap_mac"),
            "ssid": c.get("essid"),
            "signal": c.get("signal"),
            "rssi": c.get("rssi"),
            "noise": c.get("noise"),
            "tx_rate": c.get("tx_rate"),
            "rx_rate": c.get("rx_rate"),
            "uptime": c.get("uptime"),
            "is_guest": bool(c.get("is_guest")),
        })
    return {"clients": clients, "total": len(clients)}


@router.get("/{host_id}/alarms")
async def list_alarms(host_id: int, user: dict = Depends(current_user)) -> dict:
    host = await _require_ubiquiti_host(host_id)
    client = await client_for_host(host)
    try:
        data = await client.call("/proxy/network/api/s/default/stat/alarm") or []
    except UbiquitiError as exc:
        raise HTTPException(status.HTTP_502_BAD_GATEWAY, str(exc)) from exc
    finally:
        await client.close()

    alarms = []
    for a in data:
        alarms.append({
            "id": a.get("_id"),
            "message": a.get("msg"),
            "type": a.get("type"),
            "severity": _alarm_severity(a.get("type", "")),
            "device": a.get("name") or a.get("mac"),
            "time": a.get("time"),
        })
    return {"alarms": alarms, "total": len(alarms)}


@router.post("/{host_id}/devices/{mac}/restart")
async def restart_device(host_id: int, mac: str, user: dict = Depends(current_user)) -> dict:
    host = await _require_ubiquiti_host(host_id)
    client = await client_for_host(host)
    try:
        result = await client.restart_device(mac)
    except UbiquitiError as exc:
        raise HTTPException(status.HTTP_502_BAD_GATEWAY, str(exc)) from exc
    finally:
        await client.close()
    return {"ok": True, "result": result}


def _alarm_severity(alarm_type: str) -> str:
    if "disconnected" in alarm_type or "adopt" in alarm_type:
        return "critical"
    if "rogue" in alarm_type or "intrusion" in alarm_type:
        return "high"
    if "update" in alarm_type:
        return "info"
    return "warning"
