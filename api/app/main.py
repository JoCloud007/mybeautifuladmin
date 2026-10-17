from __future__ import annotations

import io
import sys
# Forcer UTF-8 sur stdout avant que uvicorn ne configure son logging
sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", line_buffering=True)
sys.stderr = io.TextIOWrapper(sys.stderr.buffer, encoding="utf-8", line_buffering=True)

import asyncio
import contextlib
import logging
from contextlib import asynccontextmanager

from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse

from .config import settings
from .db import execute, fetch_one, wait_for_db
from .agents import run_scheduler_loop as run_agents
from .checks import engine as check_engine
from .cloud import run_periodic as run_cloud
from .remediation import run_loop as run_remediation
from .audit import run_periodic as run_security_scan
from .migrations import apply as apply_migrations
from .poller import check_services, evaluate_alerts, poll_ai_endpoints, supervisor
from .scheduler import run_scheduler
from .routers import (agents, ai, auth, checks, cloud, dashboards, discovery, home, hosts, inventory, ipmi,
                      monitoring, mcp, network, notifications, protection, proxmox, prompt, remediation,
                      scheduler, security, services, stream, synology, terminal, ubiquiti, ups, updates)
from .routers import preferences as settings_router
from .security import hash_password

# Forcer UTF-8 sur le handler stdout — evite UnicodeEncodeError dans les conteneurs
_stdout_handler = logging.StreamHandler(sys.stdout)
_stdout_handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)-7s %(name)-16s %(message)s", datefmt="%H:%M:%S"))
logging.basicConfig(
    level=getattr(logging, settings.log_level.upper(), logging.INFO),
    handlers=[_stdout_handler],
)
log = logging.getLogger("mba")

# Les collecteurs font des dizaines de requêtes HTTP par cycle : au niveau INFO,
# httpx noierait le journal applicatif.
logging.getLogger("httpx").setLevel(logging.WARNING)
logging.getLogger("httpcore").setLevel(logging.WARNING)

BACKGROUND: list[asyncio.Task] = []


async def bootstrap_admin() -> None:
    existing = await fetch_one("SELECT id FROM users LIMIT 1")
    if existing:
        return
    await execute(
        "INSERT INTO users (username, password_hash, role) VALUES (:u, :p, 'admin')",
        {"u": settings.admin_user, "p": hash_password(settings.admin_password)},
    )
    log.warning("Compte admin « %s » créé — pense à changer le mot de passe.", settings.admin_user)


async def register_local_docker() -> None:
    """Si le socket Docker est monté et que le setting est activé, on s'auto-enregistre comme hôte.
    Si désactivé, on supprime l'hôte existant."""
    from .collectors.docker import socket_available

    if not socket_available():
        return

    setting = await fetch_one("SELECT value FROM settings WHERE key = 'ui'")
    val = setting.get("value") if setting else None
    show = True if not isinstance(val, dict) else val.get("show_local_docker", True)

    existing = await fetch_one("SELECT id FROM hosts WHERE address = 'local' AND kind = 'docker'")

    if not show:
        if existing:
            await supervisor.stop_worker(existing["id"])
            await execute("DELETE FROM hosts WHERE id = :id", {"id": existing["id"]})
            log.info("Hôte « Docker local » supprimé (affichage désactivé).")
        return

    if existing:
        return
    await execute(
        "INSERT INTO hosts (name, kind, address, port, meta) "
        "VALUES ('Docker local', 'docker', 'local', 0, CAST('{\"builtin\": true}' AS jsonb))"
    )
    log.info("Hôte « Docker local » enregistré depuis le socket monté.")


@asynccontextmanager
async def lifespan(app: FastAPI):
    log.info("Démarrage de MyBeautifulAdmin…")
    await wait_for_db()
    await apply_migrations()
    await bootstrap_admin()
    await register_local_docker()
    await supervisor.start()
    BACKGROUND.extend([
        asyncio.create_task(check_services(), name="services"),
        asyncio.create_task(poll_ai_endpoints(), name="ai"),
        asyncio.create_task(evaluate_alerts(), name="alerts"),
        asyncio.create_task(run_scheduler(), name="scheduler"),
        asyncio.create_task(run_security_scan(), name="security"),
        asyncio.create_task(run_agents(), name="agents"),
        asyncio.create_task(run_remediation(), name="remediation"),
        asyncio.create_task(run_cloud(), name="cloud"),
    ])
    await check_engine.start()
    log.info("Prêt — collecte toutes les %ss", settings.poll_interval)
    try:
        yield
    finally:
        log.info("Arrêt…")
        for task in BACKGROUND:
            task.cancel()
            with contextlib.suppress(asyncio.CancelledError, Exception):
                await task
        BACKGROUND.clear()
        await check_engine.stop()
        await supervisor.stop()


app = FastAPI(
    title="MyBeautifulAdmin",
    description="Monitoring et administration d'infrastructure",
    version="1.0.0",
    lifespan=lifespan,
    docs_url="/docs",
)

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

for module in (auth, hosts, inventory, monitoring, services, ai, agents, discovery,
               synology, proxmox, ipmi, protection, home, security, remediation,
               notifications, network, cloud, scheduler, updates, terminal, stream, mcp, prompt,
               ubiquiti, ups, dashboards, checks):
    app.include_router(module.router)
app.include_router(settings_router.router)


@app.get("/health", tags=["système"])
async def health() -> dict:
    try:
        await fetch_one("SELECT 1 AS ok")
        db_ok = True
    except Exception:  # noqa: BLE001
        db_ok = False
    return {
        "status": "ok" if db_ok else "degraded",
        "database": db_ok,
        "workers": len(supervisor.workers),
    }


@app.exception_handler(Exception)
async def unhandled(request, exc: Exception) -> JSONResponse:
    log.exception("Erreur non gérée sur %s", request.url.path)
    return JSONResponse(status_code=500, content={"detail": "Erreur interne"})
