"""Client NUT (Network UPS Tools) — protocole texte sur TCP.

Un serveur NUT (`upsd`) écoute par défaut sur le port 3493 et parle un petit
protocole ligne par ligne : on envoie « LIST UPS », il répond « BEGIN LIST UPS »,
une ligne « UPS <nom> "<description>" » par onduleur, puis « END LIST UPS ». Les
variables se lisent pareil (« LIST VAR <ups> » → lignes « VAR <ups> <variable>
"<valeur>" »).

Deux précautions dictent la forme du client :

* une seule connexion par cycle de collecte — certains serveurs NUT embarqués
  (ex. le boîtier 229) bannent quelques secondes tout client qui enchaîne les
  reconnexions ;
* une courte pause entre les commandes « LIST VAR » quand il y a plusieurs
  onduleurs, pour ne pas déclencher ce même bridage (rate-limit).

L'authentification est optionnelle : sans credential on se connecte
anonymement, cas le plus courant pour une lecture en lecture seule sur un LAN.
"""
from __future__ import annotations

import asyncio
import logging
import re
from typing import Any

from ..db import fetch_one
from ..vault import decrypt

log = logging.getLogger("mba.nut")

DEFAULT_PORT = 3493
DEFAULT_TIMEOUT = 5.0
# Pause entre deux LIST VAR : mitigation du rate-limit des serveurs NUT
# taquins (une requête par device, pas d'avalanche).
INTER_DEVICE_PAUSE = 0.3

# Réponses « ERR <code> » du protocole, traduites pour l'utilisateur.
ERR_HINTS = {
    "ACCESS-DENIED": "Accès refusé — vérifie l'utilisateur et le mot de passe NUT",
    "INVALID-USERNAME": "Utilisateur NUT inconnu",
    "INVALID-PASSWORD": "Mot de passe NUT incorrect",
    "USERNAME-REQUIRED": "Ce serveur NUT exige un utilisateur (USERNAME) avant toute commande",
    "PASSWORD-REQUIRED": "Ce serveur NUT exige un mot de passe (PASSWORD)",
    "UNKNOWN-COMMAND": "Commande inconnue de ce serveur NUT",
    "UNKNOWN-UPS": "Onduleur introuvable sur ce serveur NUT",
    "VAR-NOT-SUPPORTED": "Variable non gérée par ce driver NUT",
    "DATA-STALE": "Données NUT périmées — le driver ne répond plus au serveur",
    "DRIVER-NOT-CONNECTED": "Le driver NUT n'est pas démarré sur ce serveur",
    "FEATURE-NOT-SUPPORTED": "Fonction non gérée par ce serveur NUT",
    "ALREADY-LOGGED-IN": "Déjà connecté sur ce serveur NUT",
}
# Réauthentification sur une session déjà identifiée : sans gravité.
IGNORABLE_AUTH_CODES = {"ALREADY-SET-USERNAME", "ALREADY-SET-PASSWORD"}

UPS_LINE = re.compile(r'^UPS\s+(\S+)\s+"(.*)"\s*$')
VAR_LINE = re.compile(r'^VAR\s+(\S+)\s+(\S+)\s+"(.*)"\s*$')
_NUMBER = re.compile(r"[-+]?\d+(?:\.\d+)?")


class NUTError(RuntimeError):
    """Erreur de connexion ou de protocole NUT (code protocole conservé)."""

    def __init__(self, message: str, code: str = "") -> None:
        super().__init__(message)
        self.code = code


# ----------------------------------------------------------------- protocole
def _describe_err(code: str) -> str:
    if not code:
        return "Erreur NUT (réponse illisible)"
    hint = ERR_HINTS.get(code)
    return f"Serveur NUT : {hint} ({code})" if hint else f"Erreur NUT ({code})"


def _quote(value: str) -> str:
    """Échappe un argument contenant espaces ou guillemets, comme attendu par upsd."""
    if re.search(r"\s", value) or '"' in value:
        return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'
    return value


def _num(value: str | None) -> float | None:
    """« 230.0 » → 230.0 ; tolère un suffixe d'unité (« 600 s »), sinon None."""
    if value is None:
        return None
    match = _NUMBER.search(str(value))
    return float(match.group(0)) if match else None


def _first_num(variables: dict[str, str], *keys: str) -> float | None:
    for key in keys:
        value = _num(variables.get(key))
        if value is not None:
            return value
    return None


# ------------------------------------------------------------------- états
# Drapeaux NUT (ups.status) classés du moins au plus préoccupant :
# FSD (extinction forcée) > LB (batterie basse) > OB (sur batterie) > OL (secteur).
# HB/CHRG/DISCHRG/READY sont des précisions sans gravité ; tout drapeau
# inconnu (OFF, BYPASS, CAL…) rend l'état illisible → UNKNOWN.
FLAG_RANK = {
    "OL": 0, "HB": 0, "CHRG": 0, "DISCHRG": 0, "READY": 0,
    "OB": 2, "LB": 3, "FSD": 4,
}
UNKNOWN_RANK = 1  # pire que « tout va bien », mieux que « sur batterie »


def _rank(flag: str) -> int:
    return FLAG_RANK.get(flag, UNKNOWN_RANK)


def worst_flag(status: str) -> str:
    """Pire drapeau d'une chaîne d'état NUT (« OL LB » → LB, « » → UNKNOWN)."""
    flags = (status or "").split()
    if not flags:
        return "UNKNOWN"
    worst = max(flags, key=_rank)
    return worst if worst in FLAG_RANK else "UNKNOWN"


def global_state(statuses: list[str]) -> str:
    """État global pire cas sur tous les onduleurs : OL/OB/LB/FSD/UNKNOWN."""
    flags = [worst_flag(status) for status in statuses]
    return max(flags, key=_rank) if flags else "UNKNOWN"


class NUTClient:
    """Connexion texte à un serveur NUT, réutilisable sur plusieurs commandes.

    Cycle normal : `async with client:` puis `list_ups()` / `snapshot()` —
    la connexion n'est ouverte qu'une fois par cycle (rate-limit oblige).
    """

    def __init__(self, address: str, port: int = DEFAULT_PORT,
                 username: str | None = None, password: str | None = None,
                 timeout: float = DEFAULT_TIMEOUT,
                 pause: float = INTER_DEVICE_PAUSE) -> None:
        self.address = address
        self.port = int(port or DEFAULT_PORT)
        self.username = username or None
        self.password = password or None
        self.timeout = timeout
        self.pause = pause
        self._reader: asyncio.StreamReader | None = None
        self._writer: asyncio.StreamWriter | None = None

    # ------------------------------------------------------------- connexion
    async def open(self) -> None:
        if self._writer is not None:
            return
        try:
            self._reader, self._writer = await asyncio.wait_for(
                asyncio.open_connection(self.address, self.port),
                timeout=self.timeout)
        except asyncio.TimeoutError as exc:
            raise NUTError(
                f"Connexion à {self.address}:{self.port} expirée ({self.timeout:g} s)") from exc
        except OSError as exc:
            raise NUTError(
                f"Connexion à {self.address}:{self.port} impossible : {exc}") from exc
        await self._authenticate()

    async def close(self) -> None:
        writer, self._writer = self._writer, None
        self._reader = None
        if writer is None:
            return
        try:
            writer.close()
            await writer.wait_closed()
        except (ConnectionError, OSError):
            pass

    async def __aenter__(self) -> NUTClient:
        await self.open()
        return self

    async def __aexit__(self, *exc_info: Any) -> None:
        await self.close()

    async def _authenticate(self) -> None:
        """USERNAME/PASSWORD quand un credential est fourni ; anonyme sinon."""
        if self.username:
            await self._auth_cmd(f"USERNAME {_quote(self.username)}")
        if self.password:
            await self._auth_cmd(f"PASSWORD {_quote(self.password)}")

    async def _auth_cmd(self, command: str) -> None:
        try:
            await self._cmd(command)
        except NUTError as exc:
            if exc.code not in IGNORABLE_AUTH_CODES:
                raise

    # ------------------------------------------------------------- protocole
    async def _cmd(self, command: str) -> list[str]:
        """Envoie une commande et lit la réponse jusqu'à « END … » / « ERR … ».

        Les commandes « list » se terminent par « END <commande> » ; les
        commandes simples (USERNAME, PASSWORD…) répondent un simple « OK ».
        Retourne les lignes de données, BEGIN/END exclus.
        """
        if self._writer is None:
            await self.open()
        reader, writer = self._reader, self._writer
        if reader is None or writer is None:  # open() garantit le contraire
            raise NUTError("Connexion NUT indisponible")
        try:
            writer.write((command + "\n").encode())
            await writer.drain()
            lines: list[str] = []
            while True:
                raw = await asyncio.wait_for(reader.readline(), timeout=self.timeout)
                if not raw:
                    await self.close()
                    raise NUTError("Le serveur NUT a fermé la connexion")
                line = raw.decode("utf-8", "replace").strip()
                if not line:
                    continue
                if line.startswith("BEGIN "):
                    lines = []
                    continue
                if line.startswith("ERR"):
                    code = line[4:].strip().split(" ")[0] if len(line) > 3 else ""
                    raise NUTError(_describe_err(code), code)
                if line == "OK" or line.startswith("END"):
                    return lines
                lines.append(line)
        except asyncio.TimeoutError as exc:
            await self.close()  # flux potentiellement désynchronisé
            raise NUTError(
                f"Délai dépassé en attendant la réponse à « {command.split(' ', 1)[0]} »") from exc
        except (ConnectionError, OSError) as exc:
            await self.close()
            raise NUTError(f"Connexion NUT interrompue : {exc}") from exc

    async def list_ups(self) -> list[dict[str, str]]:
        """« LIST UPS » → [{name, description}, …] des onduleurs déclarés."""
        lines = await self._cmd("LIST UPS")
        out = []
        for line in lines:
            match = UPS_LINE.match(line)
            if match:
                out.append({"name": match.group(1), "description": match.group(2)})
        return out

    async def list_vars(self, ups: str) -> dict[str, str]:
        """« LIST VAR <ups> » → {variable: valeur} pour cet onduleur."""
        lines = await self._cmd(f"LIST VAR {_quote(ups)}")
        return {
            match.group(2): match.group(3)
            for line in lines
            if (match := VAR_LINE.match(line))
        }

    # ------------------------------------------------------------ collecte
    async def snapshot(self) -> dict[str, Any]:
        """Cycle complet : UNE connexion, LIST UPS puis LIST VAR par onduleur.

        Retour :
        {
          "metrics": {"ups.<device>.status": "OL LB", "ups.<device>.charge": 100.0,
                      "ups.<device>.load": …, "ups.<device>.runtime": …,
                      "ups.<device>.input_voltage": …, "ups.<device>.output_voltage": …,
                      "ups.<device>.power": …, "ups.<device>.temperature": …},
          "devices": [{name, description, model, mfr, serial, status, state,
                       charge, charge_low, load, runtime, runtime_low,
                       input_voltage, output_voltage, power, temperature}, …],
          "info": {"server": "host:port", "device_count": n,
                   "status": "OL|OB|LB|FSD|UNKNOWN"},
        }
        """
        devices: list[dict[str, Any]] = []
        metrics: dict[str, Any] = {}
        async with self:
            ups_list = await self.list_ups()
            for index, ups in enumerate(ups_list):
                if index and self.pause:
                    await asyncio.sleep(self.pause)  # mitigation rate-limit
                try:
                    variables = await self.list_vars(ups["name"])
                except NUTError as exc:
                    log.warning("NUT %s : lecture de « %s » impossible : %s",
                                self.address, ups["name"], exc)
                    continue
                device = self._describe_device(ups, variables)
                devices.append(device)
                slug = ups["name"]
                metrics[f"ups.{slug}.status"] = device["status"]
                for field in ("charge", "load", "runtime", "input_voltage",
                              "output_voltage", "power", "temperature"):
                    if device.get(field) is not None:
                        metrics[f"ups.{slug}.{field}"] = device[field]
        return {
            "metrics": metrics,
            "devices": devices,
            "info": {
                "server": f"{self.address}:{self.port}",
                "device_count": len(devices),
                "status": global_state([d["status"] for d in devices]),
            },
        }

    @staticmethod
    def _describe_device(ups: dict[str, str], variables: dict[str, str]) -> dict[str, Any]:
        charge = _num(variables.get("battery.charge"))
        output_voltage = _num(variables.get("output.voltage"))
        # Puissance : valeur mesurée si le driver la fournit, sinon U×I.
        power = _first_num(variables, "ups.realpower", "output.power", "ups.power")
        if power is None and output_voltage is not None:
            current = _num(variables.get("output.current"))
            if current is not None:
                power = round(output_voltage * current, 2)
        status = variables.get("ups.status", "")
        return {
            "name": ups["name"],
            "description": ups.get("description") or None,
            "model": variables.get("device.model") or None,
            "mfr": variables.get("device.mfr")
                   or variables.get("device.manufacturer") or None,
            "serial": variables.get("device.serial") or None,
            "status": status,
            "state": worst_flag(status),
            "charge": charge,
            "charge_low": _num(variables.get("battery.charge.low")),
            "load": _num(variables.get("ups.load")),
            "runtime": _num(variables.get("battery.runtime")),
            "runtime_low": _num(variables.get("battery.runtime.low")),
            "input_voltage": _num(variables.get("input.voltage")),
            "output_voltage": output_voltage,
            "power": power,
            "temperature": _first_num(variables, "ups.temperature",
                                      "battery.temperature"),
        }


# ----------------------------------------------------------------- fabrique
async def client_for_host(host: dict) -> NUTClient:
    """Construit le client NUT d'un hôte : adresse, port (3493 par défaut).

    Credential renseigné → décryptage du coffre puis séquence USERNAME/PASSWORD
    à la connexion ; absent → connexion anonyme (lecture publique, cas courant).
    """
    username = password = None
    cred_id = host.get("credential_id")
    if cred_id:
        cred = await fetch_one("SELECT * FROM credentials WHERE id = :id", {"id": cred_id})
        if not cred:
            raise NUTError("Credential introuvable")
        username = cred["username"] or None
        password = decrypt(cred["secret_enc"]) or None
    return NUTClient(
        address=host["address"],
        port=host.get("port") or DEFAULT_PORT,
        username=username,
        password=password,
    )
