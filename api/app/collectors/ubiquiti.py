"""Client Ubiquiti UniFi OS (API Key) — local et cloud."""
from __future__ import annotations

import logging
import re
from typing import Any

import httpx

from ..db import fetch_one
from ..vault import decrypt

log = logging.getLogger("mba.ubiquiti")


class UbiquitiError(RuntimeError):
    pass


class UbiquitiClient:
    """Client UniFi — mode local (IP directe) ou mode cloud (api.ui.com)."""

    def __init__(self, api_key: str, address: str | None = None, port: int = 443) -> None:
        self.api_key = api_key
        self.cloud_mode = address is None or address == ""
        if self.cloud_mode:
            self.base = "https://api.ui.com/v1"
            self.site_id: str | None = None
            self._site_name: str | None = None
        else:
            self.base = f"https://{address}:{port}"
            self.site_id = "default"
        # Valider TLS en mode cloud (api.ui.com a des certs valides),
        # ignorer en mode local (contrôleurs UniFi ont souvent des certificats auto-signés)
        self._client = httpx.AsyncClient(verify=self.cloud_mode, timeout=20.0, follow_redirects=True)

    async def close(self) -> None:
        await self._client.aclose()

    # ------------------------------------------------------------------ appels
    async def _resolve_site(self) -> str:
        """En mode cloud, récupère le premier site disponible."""
        if not self.cloud_mode:
            return "default"
        if self.site_id:
            return self.site_id
        headers = {"X-API-Key": self.api_key, "Accept": "application/json"}
        resp = await self._client.get(f"{self.base}/sites", headers=headers)
        if resp.status_code == 401:
            raise UbiquitiError("Cle API cloud UniFi invalide ou expiree")
        if resp.status_code != 200:
            raise UbiquitiError(f"Erreur HTTP {resp.status_code} sur /sites")
        try:
            data = resp.json()
        except ValueError as exc:
            raise UbiquitiError("Reponse /sites illisible") from exc
        if not isinstance(data, dict):
            raise UbiquitiError("Reponse /sites inattendue (pas un objet)")
        log.info("mba.ubiquiti.cloud  /sites response: %s", data)
        sites = data.get("data", [])  # La reponse cloud utilise "data", pas "sites"
        if not isinstance(sites, list) or not sites:
            raise UbiquitiError(f"Aucun site UniFi trouve sur le compte cloud (reponse: {list(data.keys())})")
        first = sites[0]
        if not isinstance(first, dict):
            raise UbiquitiError("Reponse /sites inattendue (site non-objet)")
        site_id = first.get("siteId")
        if not site_id:
            raise UbiquitiError("Site UniFi sans siteId")
        self.site_id = site_id
        self._site_name = (first.get("meta") or {}).get("name", "UniFi Cloud")
        return self.site_id  # type: ignore[return-value]

    async def _get(self, path: str) -> Any:
        """GET abstrait — gère les deux modes."""
        if self.cloud_mode:
            site_id = await self._resolve_site()
            url = f"{self.base}{path.replace('{site_id}', site_id)}"
            headers = {"X-API-Key": self.api_key, "Accept": "application/json"}
        else:
            url = f"{self.base}{path}"
            headers = {"X-API-KEY": self.api_key, "Accept": "application/json"}

        resp = await self._client.get(url, headers=headers)
        if resp.status_code == 401:
            raise UbiquitiError("Cle API UniFi invalide ou expiree")
        if resp.status_code != 200:
            raise UbiquitiError(f"Erreur HTTP {resp.status_code} sur {path}")
        try:
            return resp.json()
        except ValueError as exc:
            raise UbiquitiError(f"Reponse UniFi illisible ({resp.status_code})") from exc

    async def call(self, endpoint: str) -> Any:
        """Compatibilite ancienne — mode local uniquement."""
        if self.cloud_mode:
            raise UbiquitiError("call() non supporte en mode cloud, utilisez _get()")
        headers = {"X-API-KEY": self.api_key, "Accept": "application/json"}
        resp = await self._client.get(f"{self.base}{endpoint}", headers=headers)
        if resp.status_code == 401:
            raise UbiquitiError("Cle API UniFi invalide ou expiree")
        if resp.status_code != 200:
            raise UbiquitiError(f"Erreur HTTP {resp.status_code} sur {endpoint}")
        try:
            payload = resp.json()
        except ValueError as exc:
            raise UbiquitiError(f"Reponse UniFi illisible ({resp.status_code})") from exc
        data = payload.get("data")
        if data is None and payload.get("meta", {}).get("rc") == "error":
            msg = payload.get("meta", {}).get("msg", "Erreur API UniFi")
            raise UbiquitiError(msg)
        return data

    # -------------------------------------------------------------- collecteur
    async def snapshot(self) -> dict[str, Any]:
        if self.cloud_mode:
            return await self._snapshot_cloud()
        return await self._snapshot_local()

    async def _snapshot_cloud(self) -> dict[str, Any]:
        """Collecte via l'API cloud Site Manager (api.ui.com)."""
        site_id = await self._resolve_site()

        # Récupérer les données (certains endpoints retournent 404)
        sites_data = await self._get("/sites")
        try:
            devices_data = await self._get("/devices")
        except UbiquitiError as exc:
            if "404" not in str(exc):
                raise
            devices_data = {"data": []}
        try:
            alerts_data = await self._get("/alerts")
        except UbiquitiError as exc:
            if "404" not in str(exc):
                raise
            alerts_data = {"data": []}
        try:
            clients_data = await self._get("/clients")
        except UbiquitiError as exc:
            if "404" not in str(exc):
                raise
            clients_data = {"data": []}

        # L'API cloud enveloppe les donnees dans "data" (peut etre null ou non-liste)
        def _list(d):
            v = d.get("data") if isinstance(d, dict) else None
            return v if isinstance(v, list) else []
        def _dict(d):
            v = d.get("data") if isinstance(d, dict) else None
            return v if isinstance(v, dict) else {}

        # /devices retourne data = [{hostId, hostName, devices: [...]}, ...]
        devices_raw = _list(devices_data)
        devices: list[dict] = []
        for entry in devices_raw:
            if isinstance(entry, dict) and "devices" in entry:
                devices.extend(entry.get("devices") or [])
            elif isinstance(entry, dict):
                devices.append(entry)
        sites = _list(sites_data)
        alerts_raw = _list(alerts_data)
        clients = _list(clients_data)

        # Extraire les statistiques du site depuis /sites (pas /health)
        site_stats = {}
        if sites and isinstance(sites[0], dict):
            site_stats = sites[0].get("statistics", {}) or {}
        counts = site_stats.get("counts", {}) if isinstance(site_stats, dict) else {}

        metrics: dict[str, float] = {}
        device_list: list[dict] = []
        errors: list[dict] = []

        total_clients = counts.get("wifiClient", 0) + counts.get("wiredClient", 0)
        total_guests = counts.get("guestClient", 0)
        adopted = 0
        pending = 0
        disconnected = 0
        upgradable = 0

        # Mapper le type depuis le modele (l'API cloud ne fournit pas le champ type)
        def _type_from_model(model: str, shortname: str) -> str:
            m = (model or "").lower()
            s = (shortname or "").lower()
            if "gateway" in m or "udm" in s or "ucg" in s:
                return "gateway"
            if "switch" in m or "usw" in s:
                return "switch"
            if "ap" in m or "u7" in s or "u6" in s or "uap" in s or "lite" in m or "pro" in m:
                return "access_point"
            return "unknown"

        for dev in devices:
            device_id = dev.get("id", "")
            dev_status = dev.get("status", "")
            name = dev.get("name") or dev.get("mac") or device_id
            model = dev.get("model", "")
            shortname = dev.get("shortname", "")
            dev_type = _type_from_model(model, shortname)
            version = dev.get("version", "")
            ip = dev.get("ip", "")
            clients_count = dev.get("clients_count", 0)
            is_upgradable = bool(dev.get("updateAvailable"))

            if dev_status == "pending":
                pending += 1
            else:
                adopted += 1
                if dev_status != "online":
                    disconnected += 1
                    errors.append({
                        "device": name,
                        "mac": dev.get("mac"),
                        "type": dev_type,
                        "severity": "critical" if dev_status == "offline" else "warning",
                        "message": f"{name} {dev_status}",
                    })

            if is_upgradable:
                upgradable += 1
                errors.append({
                    "device": name,
                    "mac": dev.get("mac"),
                    "type": dev_type,
                    "severity": "info",
                    "message": f"Mise a jour firmware disponible pour {name}",
                })

            device_list.append({
                "id": device_id,
                "name": name,
                "mac": dev.get("mac"),
                "type": dev_type,
                "model": model,
                "version": version,
                "state": 1 if dev_status == "online" else 0,
                "adopted": dev_status != "pending",
                "upgradable": is_upgradable,
                "cpu": None,
                "mem": None,
                "uptime": None,
                "clients": clients_count,
                "guests": 0,
                "satisfaction": None,
                "ip": ip,
            })

        # Métriques depuis les counts de /sites
        metrics["ubiquiti.site.clients"] = float(total_clients)
        metrics["ubiquiti.site.devices.adopted"] = float(adopted)
        metrics["ubiquiti.site.devices.pending"] = float(pending)
        metrics["ubiquiti.site.devices.disconnected"] = float(disconnected)
        metrics["ubiquiti.site.devices.upgradable"] = float(upgradable)
        if isinstance(counts, dict):
            metrics["ubiquiti.site.devices.total"] = float(counts.get("totalDevice", 0))
        metrics["ubiquiti.site.devices.total"] = float(len(devices))

        # Alertes
        alarm_list = []
        for alarm in alerts_raw:
            if alarm.get("site_id") != site_id:
                continue
            alarm_list.append({
                "id": alarm.get("id"),
                "message": alarm.get("message"),
                "type": alarm.get("type"),
                "severity": alarm.get("severity", "warning"),
                "device": alarm.get("device_mac", ""),
                "time": alarm.get("timestamp"),
            })

        return {
            "metrics": metrics,
            "devices": device_list,
            "health": [{"subsystem": "site", "status": "ok", "num_user": total_clients}] if counts else [],
            "alarms": alarm_list,
            "clients": clients,
            "errors": errors,
            "info": {
                "devices_total": len(devices),
                "devices_adopted": adopted,
                "devices_pending": pending,
                "devices_disconnected": disconnected,
                "devices_upgradable": upgradable,
                "clients_total": total_clients,
                "guests_total": total_guests,
                "site_name": self._site_name or "UniFi Cloud",
                "cloud_mode": True,
            },
        }

    async def _snapshot_local(self) -> dict[str, Any]:
        """Collecte via l'API locale du contrôleur."""
        devices = await self.call("/proxy/network/api/s/default/stat/device") or []
        health = await self.call("/proxy/network/api/s/default/stat/health") or []
        alarms = await self.call("/proxy/network/api/s/default/stat/alarm") or []
        clients = await self.call("/proxy/network/api/s/default/stat/sta") or []

        metrics: dict[str, float] = {}
        device_list: list[dict] = []
        errors: list[dict] = []

        total_clients = 0
        total_guests = 0
        adopted = 0
        pending = 0
        disconnected = 0
        upgradable = 0

        for dev in devices:
            device_id = _device_id(dev)
            state = dev.get("state", 0)
            dev_type = dev.get("type", "unknown")
            name = dev.get("name") or dev.get("mac") or device_id

            if state == 1:
                adopted += 1
            elif state == 0:
                pending += 1
            else:
                disconnected += 1
                errors.append({
                    "device": name,
                    "mac": dev.get("mac"),
                    "type": dev_type,
                    "severity": "critical" if state == 4 else "warning",
                    "message": f"{name} deconnecte (state={state})",
                })

            if dev.get("upgradable"):
                upgradable += 1
                errors.append({
                    "device": name,
                    "mac": dev.get("mac"),
                    "type": dev_type,
                    "severity": "info",
                    "message": f"Mise a jour firmware disponible pour {name}",
                })

            sys_stats = dev.get("sys_stats", {})
            cpu = sys_stats.get("cpu")
            mem = sys_stats.get("mem")
            if cpu is not None:
                metrics[f"ubiquiti.device.{device_id}.cpu"] = float(cpu)
            if mem is not None:
                metrics[f"ubiquiti.device.{device_id}.mem"] = float(mem)
            if dev.get("uptime") is not None:
                metrics[f"ubiquiti.device.{device_id}.uptime"] = float(dev["uptime"])
            if dev.get("user-num_sta") is not None:
                metrics[f"ubiquiti.device.{device_id}.clients"] = float(dev["user-num_sta"])
            if dev.get("guest-num_sta") is not None:
                metrics[f"ubiquiti.device.{device_id}.guests"] = float(dev["guest-num_sta"])
            if dev.get("tx_bytes") is not None:
                metrics[f"ubiquiti.device.{device_id}.tx_bytes"] = float(dev["tx_bytes"])
            if dev.get("rx_bytes") is not None:
                metrics[f"ubiquiti.device.{device_id}.rx_bytes"] = float(dev["rx_bytes"])
            if dev.get("satisfaction") is not None:
                metrics[f"ubiquiti.device.{device_id}.score"] = float(dev["satisfaction"])

            device_list.append({
                "id": device_id,
                "name": name,
                "mac": dev.get("mac"),
                "type": dev_type,
                "model": dev.get("model"),
                "version": dev.get("version"),
                "state": state,
                "adopted": dev.get("adopted"),
                "upgradable": dev.get("upgradable"),
                "cpu": cpu,
                "mem": mem,
                "uptime": dev.get("uptime"),
                "clients": dev.get("user-num_sta"),
                "guests": dev.get("guest-num_sta"),
                "satisfaction": dev.get("satisfaction"),
                "ip": dev.get("ip"),
            })

        for h in health:
            if h.get("subsystem") == "wlan":
                total_clients = h.get("num_user", 0)
                total_guests = h.get("num_guest", 0)
                metrics["ubiquiti.site.clients"] = float(total_clients)
                metrics["ubiquiti.site.guests"] = float(total_guests)
            if h.get("subsystem") == "wan":
                if h.get("tx_bytes-r") is not None:
                    metrics["ubiquiti.site.wan.tx_rate"] = float(h["tx_bytes-r"])
                if h.get("rx_bytes-r") is not None:
                    metrics["ubiquiti.site.wan.rx_rate"] = float(h["rx_bytes-r"])
                if h.get("latency") is not None:
                    metrics["ubiquiti.site.wan.latency"] = float(h["latency"])

        metrics["ubiquiti.site.devices.adopted"] = float(adopted)
        metrics["ubiquiti.site.devices.pending"] = float(pending)
        metrics["ubiquiti.site.devices.disconnected"] = float(disconnected)
        metrics["ubiquiti.site.devices.upgradable"] = float(upgradable)
        metrics["ubiquiti.site.devices.total"] = float(len(devices))

        alarm_list = []
        for alarm in alarms:
            alarm_list.append({
                "id": alarm.get("_id"),
                "message": alarm.get("msg"),
                "type": alarm.get("type"),
                "severity": _alarm_severity(alarm.get("type", "")),
                "device": alarm.get("name") or alarm.get("mac"),
                "time": alarm.get("time"),
            })

        return {
            "metrics": metrics,
            "devices": device_list,
            "health": health,
            "alarms": alarm_list,
            "clients": clients,
            "errors": errors,
            "info": {
                "devices_total": len(devices),
                "devices_adopted": adopted,
                "devices_pending": pending,
                "devices_disconnected": disconnected,
                "devices_upgradable": upgradable,
                "clients_total": total_clients,
                "guests_total": total_guests,
                "site_name": "UniFi Local",
                "cloud_mode": False,
            },
        }

    # ---------------------------------------------------------------- actions
    async def restart_device(self, mac: str) -> Any:
        if self.cloud_mode:
            site_id = await self._resolve_site()
            headers = {"X-API-Key": self.api_key, "Accept": "application/json", "Content-Type": "application/json"}
            resp = await self._client.post(
                f"{self.base}/sites/{site_id}/devices/{mac}/restart",
                headers=headers,
            )
        else:
            headers = {"X-API-KEY": self.api_key, "Accept": "application/json", "Content-Type": "application/json"}
            resp = await self._client.post(
                f"{self.base}/proxy/network/api/s/default/cmd/devmgr",
                headers=headers,
                json={"mac": mac, "cmd": "restart"},
            )
        if resp.status_code != 200:
            raise UbiquitiError(f"Erreur HTTP {resp.status_code} au redémarrage")
        return resp.json()


# ------------------------------------------------------------------ helpers
_RE_SAFE = re.compile(r"[^a-zA-Z0-9_\-]+")


def _device_id(dev: dict) -> str:
    mac = dev.get("mac", "")
    name = dev.get("name", "")
    if mac:
        return mac.replace(":", "-")
    return _RE_SAFE.sub("-", name or "unknown").strip("-") or "unknown"


def _alarm_severity(alarm_type: str) -> str:
    if "disconnected" in alarm_type or "adopt" in alarm_type:
        return "critical"
    if "rogue" in alarm_type or "intrusion" in alarm_type:
        return "high"
    if "update" in alarm_type:
        return "info"
    return "warning"


# ------------------------------------------------------------------ factory
async def client_for_host(host: dict) -> UbiquitiClient:
    cred_id = host.get("credential_id")
    if not cred_id:
        raise UbiquitiError(f"Aucun credential UniFi pour « {host['name']} »")
    cred = await fetch_one("SELECT * FROM credentials WHERE id = :id", {"id": cred_id})
    if not cred:
        raise UbiquitiError("Credential introuvable")
    if cred["kind"] != "unifi":
        raise UbiquitiError(f"Credential kind={cred['kind']} incompatible (attendu: unifi)")

    api_key = decrypt(cred["secret_enc"]) or ""
    address = host.get("address")
    port = host.get("port") or 443

    # Adresse "cloud" ou vide → mode cloud
    if not address or address == "cloud":
        return UbiquitiClient(api_key=api_key)
    return UbiquitiClient(api_key=api_key, address=address, port=port)
