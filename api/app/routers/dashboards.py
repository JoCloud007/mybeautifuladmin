"""Tableaux de bord personnalisables.

Le layout de la vue d'ensemble vit dans la table `dashboards` (ligne « main »).
Chaque tile est un petit objet JSON typé ; le front sait les rendre et les
réordonner. Un layout vide renvoie le layout par défaut (compatibilité avec
les installations existantes : rien ne change tant qu'on n'édite pas).
"""
from __future__ import annotations

import json
from typing import Any, Literal

from fastapi import APIRouter, Depends, HTTPException, status as http_status
from pydantic import BaseModel, Field

from ..bus import bus
from ..db import execute, fetch_all, fetch_one
from ..security import current_user

router = APIRouter(prefix="/dashboards", tags=["dashboards"])

DASHBOARD_NAME = "main"

TILE_TYPES = ("stat", "hass-entity", "hosts-group", "events", "host")
STAT_METRICS = ("hosts", "cpu", "ram", "containers", "services", "updates", "health")


class Tile(BaseModel):
    # Les ids sont générés côté front (« hass-<host>-<ts> ») : on accepte large
    # à la lecture et on tronque à 80 à l'écriture, plutôt que de rejeter un
    # layout entier pour un id verbeux.
    id: str = Field(min_length=1, max_length=200)
    type: Literal["stat", "hass-entity", "hosts-group", "events", "host"]
    title: str | None = Field(default=None, max_length=120)
    # w : largeur en colonnes de la grille 4 colonnes (les tiles hôtes et
    # hass-entity restent limitées à 2 : au-delà, une carte se perd).
    w: int = Field(default=1, ge=1, le=4)
    # stat / hosts-group (kind) / events
    metric: str | None = Field(default=None, max_length=60)
    # hass-entity / host
    host_id: int | None = None
    entity_id: str | None = Field(default=None, max_length=160)


class LayoutIn(BaseModel):
    layout: list[Tile]


# ------------------------------------------------------------- layout par défaut
def default_layout() -> list[dict[str, Any]]:
    return [
        {"id": "stat-hosts", "type": "stat", "metric": "hosts", "w": 1},
        {"id": "stat-cpu", "type": "stat", "metric": "cpu", "w": 1},
        {"id": "stat-ram", "type": "stat", "metric": "ram", "w": 1},
        {"id": "stat-containers", "type": "stat", "metric": "containers", "w": 1},
        {"id": "stat-services", "type": "stat", "metric": "services", "w": 1},
        {"id": "stat-updates", "type": "stat", "metric": "updates", "w": 1},
        {"id": "hosts-all", "type": "hosts-group", "w": 2},
        {"id": "events", "type": "events", "w": 2},
    ]


async def _load_layout() -> list[dict[str, Any]]:
    row = await fetch_one("SELECT layout FROM dashboards WHERE name = :n", {"n": DASHBOARD_NAME})
    if row and isinstance(row["layout"], list) and row["layout"]:
        return row["layout"]
    return default_layout()


# ------------------------------------------------------------------------ routes
@router.get("/default")
async def get_default(user: dict = Depends(current_user)) -> dict:
    return {"layout": await _load_layout()}


@router.put("/default")
async def put_default(payload: LayoutIn, user: dict = Depends(current_user)) -> dict:
    # On normalise plutôt qu'on ne refuse : un layout rejeté en bloc peut
    # bloquer l'éditeur entier (une tile devenue invalide empêcherait même sa
    # propre suppression). Les tiles mortes sont nettoyées, pas fatales.
    known_kinds = {k["kind"] for k in await fetch_all("SELECT DISTINCT kind FROM hosts")}
    tiles: list[dict[str, Any]] = []
    for tile in payload.layout:
        if tile.type == "hass-entity" and not tile.entity_id:
            continue  # tile morte : elle n'afficherait rien
        if tile.type == "host" and not tile.host_id:
            continue
        if tile.type == "stat" and tile.metric not in STAT_METRICS:
            continue
        if len(tile.id) > 80:
            # Ids générés côté front (« hass-<entity_id>-<ts> ») : un entity_id
            # verbeux dépasse la limite. On tronque l'id, pas la tile entière.
            tile.id = tile.id[:80]
        # Un type d'hôte disparu de l'inventaire : la tile redevient « tous ».
        data = tile.model_dump(exclude_none=True)
        if tile.type == "hosts-group" and data.get("metric") and data["metric"] not in known_kinds:
            data.pop("metric")
        tiles.append(data)

    layout_json = json.dumps(tiles)
    await execute(
        "INSERT INTO dashboards (name, layout) VALUES (:n, CAST(:l AS jsonb)) "
        "ON CONFLICT (name) DO UPDATE SET layout = EXCLUDED.layout",
        {"n": DASHBOARD_NAME, "l": layout_json},
    )
    return {"layout": tiles}


@router.get("/catalog")
async def catalog(user: dict = Depends(current_user)) -> dict:
    """Tout ce que le sélecteur de tiles a besoin d'afficher en une requête :
    hubs Home Assistant + entités, métriques stat disponibles, kinds d'hôtes."""
    hubs = await fetch_all(
        "SELECT id, name, kind, status FROM hosts WHERE kind = 'homeassistant' ORDER BY name"
    )
    live = bus.latest("metrics.")
    hubs_out = []
    for hub in hubs:
        sample = live.get(f"metrics.{hub['id']}", {})
        hubs_out.append({
            **hub,
            "entities": sample.get("entities", []),
        })
    kinds = await fetch_all(
        "SELECT kind, count(*) AS n FROM hosts GROUP BY kind ORDER BY kind"
    )
    hosts = await fetch_all("SELECT id, name, kind, status FROM hosts ORDER BY name")
    return {
        "stat_metrics": STAT_METRICS,
        "hubs": hubs_out,
        "host_kinds": [{"kind": k["kind"], "count": k["n"]} for k in kinds],
        "hosts": hosts,
    }
