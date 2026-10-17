"""Router Prompt — Agent conversationnel unifié.

Le backend expose un catalogue d'outils au LLM (list_hosts, get_host_metrics,
run_action…) et orchestre le dialogue : appel au modèle, exécution des outils,
réinjection des résultats, réponse finale streamée en SSE.
"""
from __future__ import annotations

import json
import logging
import time
from typing import Any

import httpx
from fastapi import APIRouter, Depends, HTTPException, status
from fastapi.responses import StreamingResponse
from pydantic import BaseModel, Field

from ..bus import bus
from ..collectors.aiclient import normalize_kind
from ..db import execute, fetch_all, fetch_one
from ..security import current_user
from ..vault import decrypt

log = logging.getLogger("mba.prompt")

router = APIRouter(prefix="/prompt", tags=["prompt"])


# ------------------------------------------------------------------ schémas
class SessionIn(BaseModel):
    title: str = Field(default="Nouvelle conversation", min_length=1, max_length=200)
    endpoint_id: int
    model: str = Field(min_length=1)


class SessionPatch(BaseModel):
    title: str | None = Field(default=None, min_length=1, max_length=200)
    model: str | None = Field(default=None, min_length=1)


class ChatIn(BaseModel):
    content: str = Field(min_length=1)


# ------------------------------------------------------------------ tools
TOOLS: list[dict[str, Any]] = [
    {
        "type": "function",
        "function": {
            "name": "list_hosts",
            "description": "Liste tous les hôtes supervisés avec leur état (online/offline), type et adresse.",
            "parameters": {"type": "object", "properties": {}, "required": []},
        },
    },
    {
        "type": "function",
        "function": {
            "name": "get_host_metrics",
            "description": "Retourne les métriques temps réel d'un hôte : CPU, RAM, disque, température, charge.",
            "parameters": {
                "type": "object",
                "properties": {"host_id": {"type": "integer", "description": "ID de l'hôte"}},
                "required": ["host_id"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "list_containers",
            "description": "Liste les conteneurs Docker avec leur état (running/paused/exited).",
            "parameters": {"type": "object", "properties": {}, "required": []},
        },
    },
    {
        "type": "function",
        "function": {
            "name": "list_services",
            "description": "Liste les services web surveillés avec leur état (up/down).",
            "parameters": {"type": "object", "properties": {}, "required": []},
        },
    },
    {
        "type": "function",
        "function": {
            "name": "list_alerts",
            "description": "Liste les alertes actuellement déclenchées avec leur sévérité.",
            "parameters": {"type": "object", "properties": {}, "required": []},
        },
    },
    {
        "type": "function",
        "function": {
            "name": "run_action",
            "description": (
                "Exécute une action sur un hôte. Actions sûres exécutables immédiatement : "
                "upgrade_host (mise à jour paquets), restart_service (redémarrer un service systemd), "
                "restart_container (redémarrer un conteneur), pull_image (mettre à jour l'image Docker), "
                "prune_docker (nettoyer les conteneurs arrêtés). "
                "Actions nécessitant une confirmation humaine : update_stack, reboot_host, backup_guest."
            ),
            "parameters": {
                "type": "object",
                "properties": {
                    "host_id": {"type": "integer", "description": "ID de l'hôte cible"},
                    "action": {"type": "string", "description": "Nom de l'action"},
                    "params": {"type": "object", "description": "Paramètres supplémentaires (service, container, vmid…)"},
                },
                "required": ["host_id", "action"],
            },
        },
    },
]

# Actions exécutables sans confirmation
SAFE_ACTIONS = {"upgrade_host", "restart_service", "restart_container", "pull_image", "prune_docker"}


async def _tool_list_hosts() -> str:
    rows = await fetch_all(
        "SELECT id, name, kind, address, status, tags FROM hosts ORDER BY name"
    )
    return json.dumps([{"id": r["id"], "name": r["name"], "kind": r["kind"],
                        "address": r["address"], "status": r["status"],
                        "tags": r.get("tags") or []} for r in rows], ensure_ascii=False)


async def _tool_get_host_metrics(host_id: int) -> str:
    host = await fetch_one("SELECT id, name, status FROM hosts WHERE id = :id", {"id": host_id})
    if not host:
        return json.dumps({"error": "Hôte introuvable"})
    sample = bus.latest("metrics.").get(f"metrics.{host_id}", {})
    return json.dumps({
        "host_id": host_id,
        "name": host["name"],
        "status": host["status"],
        "cpu_percent": sample.get("cpu.usage"),
        "mem_percent": sample.get("mem.percent"),
        "mem_used_gb": round(sample.get("mem.used", 0) / 1e9, 2) if sample.get("mem.used") is not None else None,
        "mem_total_gb": round(sample.get("mem.total", 0) / 1e9, 2) if sample.get("mem.total") is not None else None,
        "disk_percent": sample.get("disk.percent"),
        "load_1m": sample.get("load.1"),
        "temp_cpu": sample.get("temp.cpu"),
        "uptime_s": sample.get("uptime"),
    }, ensure_ascii=False)


async def _tool_list_containers() -> str:
    rows = await fetch_all(
        "SELECT c.id, c.name, c.state, c.status, c.image, h.name AS host_name "
        "FROM containers c LEFT JOIN hosts h ON h.id = c.host_id ORDER BY c.name"
    )
    return json.dumps([{"id": r["id"], "name": r["name"], "state": r["state"],
                        "status": r["status"], "image": r["image"],
                        "host": r["host_name"]} for r in rows], ensure_ascii=False)


async def _tool_list_services() -> str:
    rows = await fetch_all(
        "SELECT id, name, url, status, response_ms, ssl_issuer FROM services ORDER BY name"
    )
    return json.dumps([{"id": r["id"], "name": r["name"], "url": r["url"],
                        "status": r["status"], "response_ms": r["response_ms"],
                        "ssl_issuer": r["ssl_issuer"]} for r in rows], ensure_ascii=False)


async def _tool_list_alerts() -> str:
    rows = await fetch_all(
        "SELECT id, host_id, metric, severity, message, fired_at "
        "FROM alerts WHERE resolved_at IS NULL ORDER BY fired_at DESC LIMIT 50"
    )
    for r in rows:
        host = await fetch_one("SELECT name FROM hosts WHERE id = :id", {"id": r["host_id"]})
        r["host_name"] = host["name"] if host else None
    return json.dumps([{"id": r["id"], "host_name": r["host_name"], "metric": r["metric"],
                        "severity": r["severity"], "message": r["message"],
                        "fired_at": r["fired_at"].isoformat() if r["fired_at"] else None}
                       for r in rows], ensure_ascii=False, default=str)


async def _tool_run_action(host_id: int, action: str, params: dict | None = None) -> str:
    from .. import actions as act

    host = await fetch_one("SELECT id, name, kind, address FROM hosts WHERE id = :id", {"id": host_id})
    if not host:
        return json.dumps({"error": "Hôte introuvable"})

    if action not in SAFE_ACTIONS:
        return json.dumps({
            "error": f"L'action '{action}' nécessite une confirmation humaine et ne peut pas être exécutée via le prompt.",
            "needs_confirmation": True,
        })

    try:
        if action == "upgrade_host":
            result = await act.upgrade_host(host, "prompt")
            return json.dumps({"success": result["status"] == "success", "output": result.get("output", "")[:500]})
        elif action == "restart_service":
            service = (params or {}).get("service", "")
            if not service:
                return json.dumps({"error": "Paramètre 'service' requis"})
            result = await act.service_action(host, service, "restart", "prompt")
            return json.dumps({"success": result["status"] == "success", "output": result.get("output", "")[:500]})
        elif action == "restart_container":
            container = (params or {}).get("container", "")
            if not container:
                return json.dumps({"error": "Paramètre 'container' requis"})
            result = await act.container_action(host, container, "restart", "prompt")
            return json.dumps({"success": result["status"] == "success", "output": result.get("output", "")[:500]})
        elif action == "pull_image":
            container = (params or {}).get("container", "")
            if not container:
                return json.dumps({"error": "Paramètre 'container' requis"})
            result = await act.container_action(host, container, "pull", "prompt")
            return json.dumps({"success": result["status"] == "success", "output": result.get("output", "")[:500]})
        elif action == "prune_docker":
            result = await act.container_action(host, "", "prune", "prompt")
            return json.dumps({"success": result["status"] == "success", "output": result.get("output", "")[:500]})
    except act.ActionError as exc:
        return json.dumps({"error": str(exc)})
    except Exception as exc:  # noqa: BLE001
        log.exception("Action échouée")
        return json.dumps({"error": str(exc)})

    return json.dumps({"error": "Action non reconnue"})


async def _execute_tool(name: str, arguments: dict) -> str:
    log.info("Tool call: %s(%s)", name, arguments)
    try:
        if name == "list_hosts":
            return await _tool_list_hosts()
        if name == "get_host_metrics":
            return await _tool_get_host_metrics(arguments.get("host_id", 0))
        if name == "list_containers":
            return await _tool_list_containers()
        if name == "list_services":
            return await _tool_list_services()
        if name == "list_alerts":
            return await _tool_list_alerts()
        if name == "run_action":
            return await _tool_run_action(
                arguments.get("host_id", 0),
                arguments.get("action", ""),
                arguments.get("params"),
            )
        return json.dumps({"error": f"Outil inconnu : {name}"})
    except Exception as exc:  # noqa: BLE001
        log.exception("Tool error")
        return json.dumps({"error": str(exc)})


# ------------------------------------------------------------------ LLM helper
SYSTEM_PROMPT = """Tu es l'assistant intelligent de MyBeautifulAdmin (MBA), une console de supervision et d'administration d'infrastructure.

Tu as accès à des outils qui te permettent d'interroger l'état de l'infrastructure et d'exécuter des actions.
Utilise les outils quand c'est nécessaire pour répondre précisément.

Règles :
- Sois concis et technique dans tes réponses.
- Quand tu utilises un outil, explique brièvement ce que tu fais.
- Pour les actions destructives (reboot, update_stack, backup), indique à l'utilisateur qu'il doit les confirmer manuellement via l'interface MBA.
- Réponds toujours en français.
"""


def _sse(payload: dict) -> str:
    return f"data: {json.dumps(payload, default=str)}\n\n"


async def _openai_chat_stream(
    endpoint: dict,
    model: str,
    messages: list[dict],
    tools: list[dict] | None = None,
):
    """Appelle l'endpoint LLM avec streaming. Gère Ollama et OpenAI-compatible."""
    kind = normalize_kind(endpoint.get("kind"))
    url = endpoint["url"].rstrip("/")
    key = endpoint.get("api_key") or decrypt(endpoint.get("api_key_enc"))

    headers: dict[str, str] = {}
    if key:
        headers["Authorization"] = f"Bearer {key}"

    # Normalise l'URL : enlève /v1 ou /api s'ils sont déjà présents
    base = url.rstrip("/")
    if base.endswith("/v1"):
        base = base[:-3]
    if base.endswith("/api"):
        base = base[:-4]

    if kind == "ollama":
        api_url = f"{base}/api/chat"
        req_payload = {
            "model": model,
            "messages": messages,
            "stream": True,
            "options": {"temperature": 0.3},
        }
    else:
        api_url = f"{base}/v1/chat/completions"
        req_payload: dict[str, Any] = {
            "model": model,
            "messages": messages,
            "stream": True,
            "temperature": 0.3,
        }
        if tools:
            req_payload["tools"] = tools
            req_payload["tool_choice"] = "auto"

    async with httpx.AsyncClient(timeout=120.0) as client:
        async with client.stream("POST", api_url, json=req_payload, headers=headers) as resp:
            if resp.status_code >= 400:
                body = await resp.aread()
                raise RuntimeError(_error_text(body))
            async for line in resp.aiter_lines():
                line = line.strip()
                if not line:
                    continue
                if kind == "ollama":
                    try:
                        chunk = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    yield chunk
                else:
                    if not line.startswith("data:"):
                        continue
                    data = line[len("data:"):].strip()
                    if data == 'n                        break':
                        break
                    try:
                        chunk = json.loads(data)
                    except json.JSONDecodeError:
                        continue
                    yield chunk


def _error_text(body: bytes) -> str:
    text = body.decode("utf-8", "replace")
    try:
        payload = json.loads(text)
    except json.JSONDecodeError:
        return text[:300]
    error = payload.get("error")
    if isinstance(error, dict):
        return str(error.get("message") or error)[:300]
    return str(error or payload.get("message") or text)[:300]


async def _build_messages(session_id: int, new_user_msg: str) -> list[dict]:
    """Construit l'historique OpenAI à partir de la base + le nouveau message."""
    rows = await fetch_all(
        "SELECT role, content, tool_calls, tool_results FROM prompt_messages "
        "WHERE session_id = :s ORDER BY created_at",
        {"s": session_id},
    )
    messages: list[dict] = [{"role": "system", "content": SYSTEM_PROMPT}]
    for r in rows:
        msg: dict[str, Any] = {"role": r["role"], "content": r["content"] or ""}
        if r["tool_calls"]:
            msg["tool_calls"] = r["tool_calls"]
        if r["tool_results"]:
            for tr in r["tool_results"]:
                messages.append({
                    "role": "tool",
                    "tool_call_id": tr["tool_call_id"],
                    "content": tr["output"],
                })
            continue
        messages.append(msg)
    messages.append({"role": "user", "content": new_user_msg})
    return messages


async def _save_message(session_id: int, role: str, content: str,
                        tool_calls: list | None = None,
                        tool_results: list | None = None,
                        stats: dict | None = None) -> None:
    await execute(
        "INSERT INTO prompt_messages (session_id, role, content, tool_calls, tool_results, stats) "
        "VALUES (:s, :r, :c, :tc, :tr, :st)",
        {"s": session_id, "r": role, "c": content,
         "tc": json.dumps(tool_calls) if tool_calls else None,
         "tr": json.dumps(tool_results) if tool_results else None,
         "st": json.dumps(stats) if stats else None},
    )
    await execute(
        "UPDATE prompt_sessions SET updated_at = now() WHERE id = :id",
        {"id": session_id},
    )


# ------------------------------------------------------------------ routes
@router.get("/sessions")
async def list_sessions(user: dict = Depends(current_user)) -> list[dict]:
    rows = await fetch_all(
        "SELECT s.*, e.name AS endpoint_name, e.kind AS endpoint_kind "
        "FROM prompt_sessions s JOIN ai_endpoints e ON e.id = s.endpoint_id "
        "ORDER BY s.updated_at DESC"
    )
    return rows


@router.post("/sessions", status_code=status.HTTP_201_CREATED)
async def create_session(payload: SessionIn, user: dict = Depends(current_user)) -> dict:
    ep = await fetch_one("SELECT id, status FROM ai_endpoints WHERE id = :id", {"id": payload.endpoint_id})
    if not ep:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Endpoint introuvable")
    session_id = await execute(
        "INSERT INTO prompt_sessions (title, endpoint_id, model) VALUES (:t, :e, :m) RETURNING id",
        {"t": payload.title, "e": payload.endpoint_id, "m": payload.model},
    )
    row = await fetch_one(
        "SELECT s.*, e.name AS endpoint_name, e.kind AS endpoint_kind "
        "FROM prompt_sessions s JOIN ai_endpoints e ON e.id = s.endpoint_id WHERE s.id = :id",
        {"id": session_id},
    )
    if not row:
        raise HTTPException(status.HTTP_500_INTERNAL_SERVER_ERROR, "Échec de création")
    return row


@router.get("/sessions/{session_id}")
async def get_session(session_id: int, user: dict = Depends(current_user)) -> dict:
    row = await fetch_one(
        "SELECT s.*, e.name AS endpoint_name, e.kind AS endpoint_kind "
        "FROM prompt_sessions s JOIN ai_endpoints e ON e.id = s.endpoint_id WHERE s.id = :id",
        {"id": session_id},
    )
    if not row:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Session introuvable")
    messages = await fetch_all(
        "SELECT id, role, content, tool_calls, tool_results, stats, created_at "
        "FROM prompt_messages WHERE session_id = :s ORDER BY created_at",
        {"s": session_id},
    )
    row["messages"] = messages
    return row


@router.patch("/sessions/{session_id}")
async def patch_session(session_id: int, payload: SessionPatch,
                        user: dict = Depends(current_user)) -> dict:
    sets, params = [], {"id": session_id}
    for key, value in payload.model_dump(exclude_unset=True).items():
        sets.append(f"{key} = :{key}")
        params[key] = value
    if not sets:
        return await get_session(session_id, user)
    await execute(f"UPDATE prompt_sessions SET {', '.join(sets)} WHERE id = :id", params)
    return await get_session(session_id, user)


@router.delete("/sessions/{session_id}", status_code=status.HTTP_204_NO_CONTENT)
async def delete_session(session_id: int, user: dict = Depends(current_user)):
    await execute("DELETE FROM prompt_sessions WHERE id = :id", {"id": session_id})
    return None


async def _build_infra_summary() -> str:
    """Construit un résumé textuel de l'infrastructure pour injection dans le prompt."""
    parts: list[str] = []

    hosts = await fetch_all("SELECT id, name, kind, address, status FROM hosts ORDER BY name")
    if hosts:
        parts.append(f"HÔTES ({len(hosts)} total) :")
        for h in hosts[:15]:
            sample = bus.latest("metrics.").get(f"metrics.{h['id']}", {})
            cpu = sample.get("cpu.usage")
            mem = sample.get("mem.percent")
            status = "✅" if h["status"] == "online" else "❌"
            parts.append(f"  - {status} {h['name']} ({h['kind']}) @ {h['address']} — CPU {cpu}% RAM {mem}%" if cpu is not None else f"  - {status} {h['name']} ({h['kind']}) @ {h['address']}")
        if len(hosts) > 15:
            parts.append(f"  ... et {len(hosts) - 15} autres")

    containers = await fetch_all("SELECT name, state FROM containers ORDER BY name LIMIT 20")
    if containers:
        running = sum(1 for c in containers if c["state"] == "running")
        parts.append(f"\nCONTENEURS : {running}/{len(containers)} en cours d'exécution")
        for c in containers[:10]:
            parts.append(f"  - {c['name']} : {c['state']}")

    services = await fetch_all("SELECT name, status FROM services ORDER BY name LIMIT 10")
    if services:
        up = sum(1 for s in services if s["status"] == "up")
        parts.append(f"\nSERVICES WEB : {up}/{len(services)} up")

    alerts = await fetch_all("SELECT severity, message FROM alerts WHERE resolved_at IS NULL LIMIT 5")
    if alerts:
        parts.append(f"\nALERTES ACTIVES ({len(alerts)}) :")
        for a in alerts:
            parts.append(f"  - [{a['severity']}] {a['message']}")

    return "\n".join(parts)


@router.post("/sessions/{session_id}/chat")
async def chat(session_id: int, payload: ChatIn, user: dict = Depends(current_user)):
    session = await fetch_one(
        "SELECT s.*, e.url, e.kind, e.api_key_enc FROM prompt_sessions s "
        "JOIN ai_endpoints e ON e.id = s.endpoint_id WHERE s.id = :id",
        {"id": session_id},
    )
    if not session:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Session introuvable")

    await _save_message(session_id, "user", payload.content)
    messages = await _build_messages(session_id, payload.content)

    async def _consume_chunks(stream_iter, buffer_ref: list, content_ref: list):
        """Consomme un générateur de chunks et remplit les buffers."""
        async for chunk in stream_iter:
            if session["kind"] == "ollama":
                msg = chunk.get("message", {})
                if msg.get("content"):
                    content_ref[0] += msg["content"]
                    yield _sse({"type": "content", "content": msg["content"]})
                if chunk.get("done"):
                    break
            else:
                delta = (chunk.get("choices") or [{}])[0].get("delta", {})
                if delta.get("tool_calls"):
                    for tc in delta["tool_calls"]:
                        idx = tc.get("index", 0)
                        while len(buffer_ref) <= idx:
                            buffer_ref.append({"id": "", "type": "function", "function": {"name": "", "arguments": ""}})
                        if tc.get("id"):
                            buffer_ref[idx]["id"] = tc["id"]
                        func = tc.get("function", {})
                        if func.get("name"):
                            buffer_ref[idx]["function"]["name"] = func["name"]
                        if func.get("arguments"):
                            buffer_ref[idx]["function"]["arguments"] += func["arguments"]
                if delta.get("content"):
                    content_ref[0] += delta["content"]
                    yield _sse({"type": "content", "content": delta["content"]})

    async def stream():
        try:
            tool_calls_buffer: list[dict] = []
            content_buffer = ""
            try:
                async for item in _consume_chunks(
                    _openai_chat_stream(session, session["model"], messages, TOOLS),
                    tool_calls_buffer, [content_buffer],
                ):
                    yield item
            except RuntimeError as exc:
                err = str(exc).lower()
                if "tool" in err or "auto" in err or "tool-call-parser" in err:
                    tool_calls_buffer.clear()
                    content_buffer = ""
                    # Enrichir le prompt avec un résumé infrastructure
                    infra_summary = await _build_infra_summary()
                    enriched_system = SYSTEM_PROMPT + "\n\nRÉSUMÉ INFRASTRUCTURE (données en temps réel) :\n" + infra_summary
                    messages[0] = {"role": "system", "content": enriched_system}
                    yield _sse({"type": "content", "content": "(Mode conversation sans outils — résumé infra injecté dans le contexte)\n\n"})
                    async for item in _consume_chunks(
                        _openai_chat_stream(session, session["model"], messages, None),
                        tool_calls_buffer, [content_buffer],
                    ):
                        yield item
                else:
                    raise

            if tool_calls_buffer:
                parsed_calls = []
                for tc in tool_calls_buffer:
                    if tc["function"].get("name"):
                        try:
                            args = json.loads(tc["function"]["arguments"]) if tc["function"]["arguments"] else {}
                        except json.JSONDecodeError:
                            args = {}
                        parsed_calls.append({
                            "id": tc["id"],
                            "name": tc["function"]["name"],
                            "arguments": args,
                        })
                        yield _sse({"type": "tool_call", "name": tc["function"]["name"], "arguments": args})

                tool_results = []
                for tc in parsed_calls:
                    output = await _execute_tool(tc["name"], tc["arguments"])
                    tool_results.append({"tool_call_id": tc["id"], "output": output})
                    yield _sse({"type": "tool_result", "name": tc["name"], "output": output})

                await _save_message(session_id, "assistant", content_buffer, tool_calls=parsed_calls)

                for tr in tool_results:
                    messages.append({
                        "role": "tool",
                        "tool_call_id": tr["tool_call_id"],
                        "content": tr["output"],
                    })

                messages.append({"role": "assistant", "content": content_buffer,
                                 "tool_calls": [{"id": tc["id"], "type": "function",
                                                "function": {"name": tc["name"], "arguments": json.dumps(tc["arguments"])}}
                                               for tc in parsed_calls]})

                final_content = ""
                async for chunk in _openai_chat_stream(session, session["model"], messages):
                    if session["kind"] == "ollama":
                        msg = chunk.get("message", {})
                        if msg.get("content"):
                            final_content += msg["content"]
                            yield _sse({"type": "content", "content": msg["content"]})
                    else:
                        delta = (chunk.get("choices") or [{}])[0].get("delta", {})
                        if delta.get("content"):
                            final_content += delta["content"]
                            yield _sse({"type": "content", "content": delta["content"]})

                await _save_message(session_id, "assistant", final_content, tool_results=tool_results)
                yield _sse({"type": "done", "content": final_content})
            else:
                await _save_message(session_id, "assistant", content_buffer)
                yield _sse({"type": "done", "content": content_buffer})

        except Exception as exc:  # noqa: BLE001
            log.exception("Erreur chat prompt")
            yield _sse({"type": "error", "error": str(exc)[:300]})
        yield _sse({"type": "finished"})

    return StreamingResponse(stream(), media_type="text/event-stream",
                             headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"})
