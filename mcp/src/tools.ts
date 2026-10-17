import { Tool } from "@modelcontextprotocol/sdk/types.js";
import { mba } from "./mba-client.js";
import { check } from "./policy.js";

async function guard(method: "GET" | "POST" | "PUT" | "PATCH" | "DELETE", domain: string, action: string) {
  const result = await check(method, domain, action);
  if (!result.allowed) {
    throw new Error(result.reason);
  }
}

function ok(data: unknown) {
  return { content: [{ type: "text" as const, text: JSON.stringify(data, null, 2) }] };
}

export const tools: Tool[] = [
  {
    name: "mba_overview",
    description: "Vue d'ensemble du parc : hôtes, conteneurs, alertes, événements",
    inputSchema: { type: "object", properties: {}, required: [] },
  },
  {
    name: "mba_list_hosts",
    description: "Liste tous les hôtes supervisés",
    inputSchema: { type: "object", properties: {}, required: [] },
  },
  {
    name: "mba_get_host",
    description: "Détail d'un hôte avec métriques live",
    inputSchema: {
      type: "object",
      properties: { host_id: { type: "number", description: "ID de l'hôte" } },
      required: ["host_id"],
    },
  },
  {
    name: "mba_create_host",
    description: "Créer un nouvel hôte",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string" },
        kind: { type: "string", enum: ["linux", "proxmox", "synology", "docker", "pbs", "homeassistant", "ipmi", "generic"] },
        address: { type: "string" },
        port: { type: "number" },
        credential_id: { type: "number" },
        tags: { type: "array", items: { type: "string" } },
        enabled: { type: "boolean" },
      },
      required: ["name", "kind", "address"],
    },
  },
  {
    name: "mba_update_host",
    description: "Modifier un hôte existant",
    inputSchema: {
      type: "object",
      properties: {
        host_id: { type: "number" },
        name: { type: "string" },
        kind: { type: "string" },
        address: { type: "string" },
        port: { type: "number" },
        credential_id: { type: "number" },
        tags: { type: "array", items: { type: "string" } },
        enabled: { type: "boolean" },
      },
      required: ["host_id"],
    },
  },
  {
    name: "mba_delete_host",
    description: "Supprimer un hôte",
    inputSchema: {
      type: "object",
      properties: { host_id: { type: "number" } },
      required: ["host_id"],
    },
  },
  {
    name: "mba_host_metrics",
    description: "Séries temporelles d'un hôte",
    inputSchema: {
      type: "object",
      properties: {
        host_id: { type: "number" },
        metrics: { type: "string", description: "Liste séparée par des virgules (ex: cpu.usage,mem.percent)" },
        range: { type: "string", enum: ["5m", "15m", "1h", "6h", "24h", "7d", "30d"], default: "1h" },
      },
      required: ["host_id", "metrics"],
    },
  },
  {
    name: "mba_host_live",
    description: "Métriques temps réel d'un hôte",
    inputSchema: {
      type: "object",
      properties: { host_id: { type: "number" } },
      required: ["host_id"],
    },
  },
  {
    name: "mba_host_exec",
    description: "Exécuter une commande SSH sur un hôte Linux",
    inputSchema: {
      type: "object",
      properties: {
        host_id: { type: "number" },
        command: { type: "string", description: "Commande à exécuter (max 4000 caractères)" },
        timeout: { type: "number", default: 120 },
      },
      required: ["host_id", "command"],
    },
  },
  {
    name: "mba_host_power",
    description: "Action power sur un hôte (reboot, shutdown)",
    inputSchema: {
      type: "object",
      properties: {
        host_id: { type: "number" },
        action: { type: "string", enum: ["reboot", "shutdown"] },
      },
      required: ["host_id", "action"],
    },
  },
  {
    name: "mba_host_upgrade",
    description: "Mettre à jour les paquets d'un hôte Linux",
    inputSchema: {
      type: "object",
      properties: { host_id: { type: "number" } },
      required: ["host_id"],
    },
  },
  {
    name: "mba_list_containers",
    description: "Liste tous les conteneurs Docker",
    inputSchema: {
      type: "object",
      properties: { host_id: { type: "number", description: "Optionnel : filtrer par hôte" } },
      required: [],
    },
  },
  {
    name: "mba_container_action",
    description: "Action sur un conteneur Docker (start, stop, restart)",
    inputSchema: {
      type: "object",
      properties: {
        host_id: { type: "number" },
        ext_id: { type: "string", description: "ID du conteneur" },
        action: { type: "string", enum: ["start", "stop", "restart"] },
      },
      required: ["host_id", "ext_id", "action"],
    },
  },
  {
    name: "mba_compose_action",
    description: "Action sur une pile docker compose",
    inputSchema: {
      type: "object",
      properties: {
        host_id: { type: "number" },
        project: { type: "string" },
        action: { type: "string", enum: ["start", "stop", "restart", "update"] },
      },
      required: ["host_id", "project", "action"],
    },
  },
  {
    name: "mba_docker_prune",
    description: "Nettoyage Docker (containers, images, volumes, networks, build_cache)",
    inputSchema: {
      type: "object",
      properties: {
        host_id: { type: "number" },
        targets: {
          type: "array",
          items: { type: "string", enum: ["containers", "images", "images_all", "volumes", "networks", "build_cache"] },
        },
      },
      required: ["host_id", "targets"],
    },
  },
  {
    name: "mba_list_proxmox_clusters",
    description: "Liste les clusters Proxmox",
    inputSchema: { type: "object", properties: {}, required: [] },
  },
  {
    name: "mba_list_proxmox_guests",
    description: "Liste les VM/LXC d'un cluster Proxmox",
    inputSchema: {
      type: "object",
      properties: { host_id: { type: "number" } },
      required: ["host_id"],
    },
  },
  {
    name: "mba_proxmox_guest_power",
    description: "Power action sur une VM/LXC Proxmox",
    inputSchema: {
      type: "object",
      properties: {
        host_id: { type: "number" },
        kind: { type: "string", enum: ["qemu", "lxc"] },
        vmid: { type: "number" },
        action: { type: "string", enum: ["start", "stop", "shutdown", "reboot", "reset", "suspend", "resume"] },
      },
      required: ["host_id", "kind", "vmid", "action"],
    },
  },
  {
    name: "mba_proxmox_guest_config",
    description: "Modifier la config d'une VM/LXC Proxmox",
    inputSchema: {
      type: "object",
      properties: {
        host_id: { type: "number" },
        kind: { type: "string", enum: ["qemu", "lxc"] },
        vmid: { type: "number" },
        cores: { type: "number" },
        memory: { type: "number", description: "En Mio" },
        name: { type: "string" },
        description: { type: "string" },
        onboot: { type: "boolean" },
        tags: { type: "string" },
      },
      required: ["host_id", "kind", "vmid"],
    },
  },
  {
    name: "mba_proxmox_snapshots",
    description: "Liste les snapshots d'une VM/LXC",
    inputSchema: {
      type: "object",
      properties: {
        host_id: { type: "number" },
        kind: { type: "string", enum: ["qemu", "lxc"] },
        vmid: { type: "number" },
      },
      required: ["host_id", "kind", "vmid"],
    },
  },
  {
    name: "mba_proxmox_create_snapshot",
    description: "Créer un snapshot d'une VM/LXC",
    inputSchema: {
      type: "object",
      properties: {
        host_id: { type: "number" },
        kind: { type: "string", enum: ["qemu", "lxc"] },
        vmid: { type: "number" },
        name: { type: "string" },
        description: { type: "string" },
        vmstate: { type: "boolean" },
      },
      required: ["host_id", "kind", "vmid", "name"],
    },
  },
  {
    name: "mba_proxmox_delete_snapshot",
    description: "Supprimer un snapshot d'une VM/LXC",
    inputSchema: {
      type: "object",
      properties: {
        host_id: { type: "number" },
        kind: { type: "string", enum: ["qemu", "lxc"] },
        vmid: { type: "number" },
        name: { type: "string", description: "Nom du snapshot" },
      },
      required: ["host_id", "kind", "vmid", "name"],
    },
  },
  {
    name: "mba_proxmox_rollback",
    description: "Rollback un snapshot d'une VM/LXC",
    inputSchema: {
      type: "object",
      properties: {
        host_id: { type: "number" },
        kind: { type: "string", enum: ["qemu", "lxc"] },
        vmid: { type: "number" },
        name: { type: "string", description: "Nom du snapshot" },
      },
      required: ["host_id", "kind", "vmid", "name"],
    },
  },
  {
    name: "mba_list_services",
    description: "Liste les services web supervisés",
    inputSchema: { type: "object", properties: {}, required: [] },
  },
  {
    name: "mba_service_check",
    description: "Force un check immédiat d'un service web",
    inputSchema: {
      type: "object",
      properties: { service_id: { type: "number" } },
      required: ["service_id"],
    },
  },
  {
    name: "mba_ai_overview",
    description: "Vue d'ensemble des endpoints IA",
    inputSchema: { type: "object", properties: {}, required: [] },
  },
  {
    name: "mba_ai_chat",
    description: "Discuter avec un modèle IA (streaming non supporté via MCP)",
    inputSchema: {
      type: "object",
      properties: {
        endpoint_id: { type: "number" },
        model: { type: "string" },
        messages: { type: "array", items: { type: "object" } },
        temperature: { type: "number" },
      },
      required: ["endpoint_id", "model", "messages"],
    },
  },
  {
    name: "mba_list_events",
    description: "Journal d'événements",
    inputSchema: {
      type: "object",
      properties: {
        limit: { type: "number", default: 200 },
        level: { type: "string", enum: ["info", "warning", "critical"] },
        host_id: { type: "number" },
        search: { type: "string" },
      },
      required: [],
    },
  },
  {
    name: "mba_list_alerts",
    description: "Alertes en cours",
    inputSchema: {
      type: "object",
      properties: { state: { type: "string", enum: ["firing", "acked"], default: "firing" } },
      required: [],
    },
  },
  {
    name: "mba_ack_alert",
    description: "Acquitter une alerte",
    inputSchema: {
      type: "object",
      properties: { alert_id: { type: "number" } },
      required: ["alert_id"],
    },
  },
  {
    name: "mba_monitoring_catalog",
    description: "Catalog des métriques disponibles",
    inputSchema: { type: "object", properties: {}, required: [] },
  },
  {
    name: "mba_monitoring_series",
    description: "Séries multi-hôtes",
    inputSchema: {
      type: "object",
      properties: {
        hosts: { type: "string", description: "IDs séparés par des virgules" },
        metrics: { type: "string", description: "Métriques séparées par des virgules" },
        range: { type: "string", enum: ["5m", "15m", "1h", "6h", "24h", "7d", "30d"], default: "1h" },
      },
      required: ["hosts", "metrics"],
    },
  },
  {
    name: "mba_inventory",
    description: "Inventaire matériel du parc",
    inputSchema: { type: "object", properties: {}, required: [] },
  },
  {
    name: "mba_list_credentials",
    description: "Liste les identifiants (sans secrets)",
    inputSchema: { type: "object", properties: {}, required: [] },
  },
];

export async function handleTool(name: string, args: Record<string, unknown>) {
  switch (name) {
    case "mba_overview":
      return ok(await mba.get("/overview"));

    case "mba_list_hosts":
      return ok(await mba.get("/hosts"));

    case "mba_get_host": {
      const id = args.host_id as number;
      return ok(await mba.get(`/hosts/${id}`));
    }

    case "mba_create_host": {
      await guard("POST", "hosts", "allow_create");
      return ok(await mba.post("/hosts", args));
    }

    case "mba_update_host": {
      await guard("PATCH", "hosts", "allow_update");
      const hostId = args.host_id as number;
      const { host_id: _, ...body } = args;
      return ok(await mba.patch(`/hosts/${hostId}`, body));
    }

    case "mba_delete_host": {
      await guard("DELETE", "hosts", "allow_delete");
      return ok(await mba.del(`/hosts/${args.host_id}`));
    }

    case "mba_host_metrics": {
      const { host_id, metrics, range = "1h" } = args;
      return ok(await mba.get(`/hosts/${host_id}/metrics`, { params: { metrics, range } }));
    }

    case "mba_host_live": {
      return ok(await mba.get(`/hosts/${args.host_id}/live`));
    }

    case "mba_host_exec": {
      await guard("POST", "hosts", "allow_exec");
      const { host_id, command, timeout = 120 } = args;
      return ok(await mba.post(`/hosts/${host_id}/exec`, { command, timeout }));
    }

    case "mba_host_power": {
      await guard("POST", "hosts", "allow_power");
      return ok(await mba.post(`/hosts/${args.host_id}/power/${args.action}`));
    }

    case "mba_host_upgrade": {
      await guard("POST", "hosts", "allow_upgrade");
      return ok(await mba.post(`/hosts/${args.host_id}/upgrade`));
    }

    case "mba_list_containers": {
      const params: Record<string, unknown> = {};
      if (args.host_id) params.host_id = args.host_id;
      return ok(await mba.get("/containers", { params }));
    }

    case "mba_container_action": {
      await guard("POST", "docker", "allow_container_action");
      return ok(await mba.post(`/hosts/${args.host_id}/containers/${args.ext_id}/${args.action}`));
    }

    case "mba_compose_action": {
      if (args.action === "update") {
        await guard("POST", "docker", "allow_compose_update");
      }
      return ok(await mba.post(`/hosts/${args.host_id}/projects/${args.project}/${args.action}`));
    }

    case "mba_docker_prune": {
      await guard("POST", "docker", "allow_prune");
      return ok(await mba.post(`/hosts/${args.host_id}/docker/prune`, { targets: args.targets }));
    }

    case "mba_list_proxmox_clusters": {
      return ok(await mba.get("/proxmox/hosts"));
    }

    case "mba_list_proxmox_guests": {
      return ok(await mba.get(`/proxmox/${args.host_id}/guests`));
    }

    case "mba_proxmox_guest_power": {
      await guard("POST", "proxmox", "allow_guest_power");
      const { host_id, kind, vmid, action } = args;
      return ok(await mba.post(`/proxmox/${host_id}/guests/${kind}/${vmid}/power/${action}`));
    }

    case "mba_proxmox_guest_config": {
      await guard("PATCH", "proxmox", "allow_config");
      const { host_id, kind, vmid, ...body } = args;
      return ok(await mba.patch(`/proxmox/${host_id}/guests/${kind}/${vmid}/config`, body));
    }

    case "mba_proxmox_snapshots": {
      const { host_id, kind, vmid } = args;
      return ok(await mba.get(`/proxmox/${host_id}/guests/${kind}/${vmid}`));
    }

    case "mba_proxmox_create_snapshot": {
      await guard("POST", "proxmox", "allow_snapshots");
      const { host_id, kind, vmid, name, description = "", vmstate = false } = args;
      return ok(await mba.post(`/proxmox/${host_id}/guests/${kind}/${vmid}/snapshots`, { name, description, vmstate }));
    }

    case "mba_proxmox_delete_snapshot": {
      await guard("DELETE", "proxmox", "allow_delete_snapshots");
      const { host_id, kind, vmid, name } = args;
      return ok(await mba.del(`/proxmox/${host_id}/guests/${kind}/${vmid}/snapshots/${name}`));
    }

    case "mba_proxmox_rollback": {
      await guard("POST", "proxmox", "allow_rollback");
      const { host_id, kind, vmid, name } = args;
      return ok(await mba.post(`/proxmox/${host_id}/guests/${kind}/${vmid}/snapshots/${name}/rollback`));
    }

    case "mba_list_services": {
      return ok(await mba.get("/services"));
    }

    case "mba_service_check": {
      return ok(await mba.post(`/services/${args.service_id}/check`));
    }

    case "mba_ai_overview": {
      return ok(await mba.get("/ai/overview"));
    }

    case "mba_ai_chat": {
      await guard("POST", "ai", "allow_chat");
      const { endpoint_id, model, messages, temperature } = args;
      return ok(await mba.post(`/ai/endpoints/${endpoint_id}/chat`, { model, messages, temperature }));
    }

    case "mba_list_events": {
      const params: Record<string, unknown> = { limit: args.limit ?? 200 };
      if (args.level) params.level = args.level;
      if (args.host_id) params.host_id = args.host_id;
      if (args.search) params.search = args.search;
      return ok(await mba.get("/events", { params }));
    }

    case "mba_list_alerts": {
      return ok(await mba.get("/alerts", { params: { state: args.state ?? "firing" } }));
    }

    case "mba_ack_alert": {
      return ok(await mba.post(`/alerts/${args.alert_id}/ack`));
    }

    case "mba_monitoring_catalog": {
      return ok(await mba.get("/monitoring/catalog"));
    }

    case "mba_monitoring_series": {
      const { hosts, metrics, range = "1h" } = args;
      return ok(await mba.get("/monitoring/series", { params: { hosts, metrics, range } }));
    }

    case "mba_inventory": {
      return ok(await mba.get("/inventory"));
    }

    case "mba_list_credentials": {
      return ok(await mba.get("/credentials"));
    }

    default:
      throw new Error(`Outil inconnu : ${name}`);
  }
}
