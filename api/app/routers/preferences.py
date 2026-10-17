from __future__ import annotations

import json
from typing import Any

from fastapi import APIRouter, Depends
from pydantic import BaseModel

from ..db import execute, fetch_one
from ..poller import supervisor
from ..security import current_user

router = APIRouter(prefix="/settings", tags=["settings"])


class UISettings(BaseModel):
    show_local_docker: bool = True


@router.get("/ui")
async def get_ui_settings(user: dict = Depends(current_user)) -> dict[str, Any]:
    row = await fetch_one("SELECT value FROM settings WHERE key = 'ui'")
    value = row.get("value") if row else {}
    return {"show_local_docker": value.get("show_local_docker", True)}


@router.put("/ui")
async def put_ui_settings(payload: UISettings, user: dict = Depends(current_user)) -> dict[str, Any]:
    # Enregistrer le setting
    await execute(
        "INSERT INTO settings (key, value) VALUES ('ui', CAST(:v AS jsonb)) "
        "ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value",
        {"v": json.dumps({"show_local_docker": payload.show_local_docker})},
    )

    # Action immédiate : ajouter ou supprimer l'hôte Docker local
    if payload.show_local_docker:
        # Vérifier si le socket Docker est dispo et créer l'hôte s'il n'existe pas
        from ..collectors.docker import socket_available
        if socket_available():
            existing = await fetch_one("SELECT id FROM hosts WHERE address = 'local' AND kind = 'docker'")
            if not existing:
                await execute(
                    "INSERT INTO hosts (name, kind, address, port, meta) "
                    "VALUES ('Docker local', 'docker', 'local', 0, CAST('{\"builtin\": true}' AS jsonb))"
                )
                await supervisor.sync()
    else:
        # Supprimer l'hôte Docker local s'il existe
        host = await fetch_one("SELECT id FROM hosts WHERE address = 'local' AND kind = 'docker'")
        if host:
            await supervisor.stop_worker(host["id"])
            await execute("DELETE FROM hosts WHERE id = :id", {"id": host["id"]})

    return {"show_local_docker": payload.show_local_docker}
