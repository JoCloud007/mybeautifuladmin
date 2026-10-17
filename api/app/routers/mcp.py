"""Router pour la gestion des policies MCP.

Les policies définissent les capabilities du MCP server : mode read-only,
restrictions par domaine (hosts, proxmox, docker, services, ai, credentials,
inventory). Le MCP server les récupère via GET /mcp/policies/active.
"""
from __future__ import annotations

from typing import Any

from fastapi import APIRouter, Depends, HTTPException, status
from pydantic import BaseModel, Field

from ..db import execute, fetch_all, fetch_one
from ..security import current_user

router = APIRouter(prefix="/mcp", tags=["mcp"])


class PolicyIn(BaseModel):
    name: str = Field(min_length=1, max_length=120)
    description: str | None = None
    read_only: bool = False
    restrictions: dict[str, Any] = Field(default_factory=dict)
    enabled: bool = True


class PolicyPatch(BaseModel):
    name: str | None = Field(default=None, min_length=1, max_length=120)
    description: str | None = None
    read_only: bool | None = None
    restrictions: dict[str, Any] | None = None
    enabled: bool | None = None


@router.get("/policies")
async def list_policies(user: dict = Depends(current_user)) -> list[dict]:
    """Liste toutes les policies MCP."""
    return await fetch_all(
        "SELECT id, name, description, read_only, restrictions, enabled, created_at, updated_at "
        "FROM mcp_policies ORDER BY created_at DESC"
    )


async def _require_policy(policy_id: int) -> dict:
    policy = await fetch_one(
        "SELECT * FROM mcp_policies WHERE id = :id",
        {"id": policy_id},
    )
    if not policy:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Policy introuvable")
    return policy


@router.get("/policies/active")
async def active_policy(user: dict = Depends(current_user)) -> dict:
    """Retourne la policy active (première policy enabled, la plus récente).

    Le MCP server appelle ce endpoint au démarrage pour connaître ses restrictions.
    """
    policy = await fetch_one(
        "SELECT id, name, description, read_only, restrictions, enabled, created_at, updated_at "
        "FROM mcp_policies WHERE enabled = TRUE ORDER BY updated_at DESC, id DESC LIMIT 1"
    )
    if not policy:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Aucune policy active")
    return policy


@router.get("/policies/{policy_id}")
async def get_policy(policy_id: int, user: dict = Depends(current_user)) -> dict:
    """Détail d'une policy MCP."""
    return await _require_policy(policy_id)


@router.post("/policies", status_code=status.HTTP_201_CREATED)
async def create_policy(payload: PolicyIn, user: dict = Depends(current_user)) -> dict:
    """Créer une nouvelle policy MCP."""
    existing = await fetch_one("SELECT id FROM mcp_policies WHERE name = :n", {"n": payload.name})
    if existing:
        raise HTTPException(status.HTTP_409_CONFLICT, f"Une policy nommée « {payload.name} » existe déjà")

    policy_id = await execute(
        """INSERT INTO mcp_policies (name, description, read_only, restrictions, enabled)
           VALUES (:name, :desc, :ro, CAST(:rest AS jsonb), :enabled) RETURNING id""",
        {
            "name": payload.name,
            "desc": payload.description,
            "ro": payload.read_only,
            "rest": __import__("json").dumps(payload.restrictions),
            "enabled": payload.enabled,
        },
    )
    return await _require_policy(policy_id)


@router.patch("/policies/{policy_id}")
async def update_policy(policy_id: int, payload: PolicyPatch, user: dict = Depends(current_user)) -> dict:
    """Modifier une policy MCP."""
    current = await fetch_one("SELECT * FROM mcp_policies WHERE id = :id", {"id": policy_id})
    if not current:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Policy introuvable")

    fields = payload.model_dump(exclude_unset=True)
    if not fields:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "Aucune modification demandée")

    if "name" in fields:
        clash = await fetch_one(
            "SELECT id FROM mcp_policies WHERE name = :n AND id <> :id",
            {"n": fields["name"], "id": policy_id},
        )
        if clash:
            raise HTTPException(status.HTTP_409_CONFLICT, "Ce nom est déjà pris")

    sets, params = [], {"id": policy_id}
    for key, value in fields.items():
        if key == "restrictions":
            sets.append("restrictions = CAST(:restrictions AS jsonb)")
            params["restrictions"] = __import__("json").dumps(value)
        elif key == "read_only":
            sets.append("read_only = :read_only")
            params["read_only"] = value
        elif key == "enabled":
            sets.append("enabled = :enabled")
            params["enabled"] = value
        elif key == "description":
            sets.append("description = :description")
            params["description"] = value
        elif key == "name":
            sets.append("name = :name")
            params["name"] = value

    sets.append("updated_at = now()")
    await execute(f"UPDATE mcp_policies SET {', '.join(sets)} WHERE id = :id", params)

    return await _require_policy(policy_id)


@router.delete("/policies/{policy_id}", status_code=status.HTTP_204_NO_CONTENT)
async def delete_policy(policy_id: int, user: dict = Depends(current_user)):
    """Supprimer une policy MCP."""
    from fastapi import Response
    current = await fetch_one("SELECT * FROM mcp_policies WHERE id = :id", {"id": policy_id})
    if not current:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Policy introuvable")
    if current["name"] == "default":
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "La policy « default » ne peut pas être supprimée")
    await execute("DELETE FROM mcp_policies WHERE id = :id", {"id": policy_id})
    return Response(status_code=status.HTTP_204_NO_CONTENT)


# --------------------------------------------------------------- server config

class ServerConfigIn(BaseModel):
    port: int = Field(ge=1, le=65535, default=3000)
    transport: str = Field(default="stdio", pattern=r"^(stdio|http)$")
    host: str = Field(default="0.0.0.0")


async def _require_config() -> dict:
    config = await fetch_one("SELECT * FROM mcp_server_config LIMIT 1")
    if not config:
        await execute(
            "INSERT INTO mcp_server_config (port, transport, host) VALUES (3000, 'stdio', '0.0.0.0')"
        )
        config = await fetch_one("SELECT * FROM mcp_server_config LIMIT 1")
    if not config:
        raise HTTPException(status.HTTP_500_INTERNAL_SERVER_ERROR, "Impossible de créer la config MCP")
    return config


@router.get("/config")
async def get_server_config(user: dict = Depends(current_user)) -> dict:
    """Configuration du serveur MCP (port, transport)."""
    return await _require_config()


@router.put("/config")
async def update_server_config(payload: ServerConfigIn, user: dict = Depends(current_user)) -> dict:
    """Modifier la configuration du serveur MCP."""
    config = await fetch_one("SELECT * FROM mcp_server_config LIMIT 1")
    if config:
        await execute(
            """UPDATE mcp_server_config
               SET port = :port, transport = :transport, host = :host, updated_at = now()""",
            {"port": payload.port, "transport": payload.transport, "host": payload.host},
        )
    else:
        await execute(
            """INSERT INTO mcp_server_config (port, transport, host)
               VALUES (:port, :transport, :host)""",
            {"port": payload.port, "transport": payload.transport, "host": payload.host},
        )
    return await _require_config()
