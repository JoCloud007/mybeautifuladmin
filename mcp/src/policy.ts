import { mba, Policy } from "./mba-client.js";

type HttpMethod = "GET" | "POST" | "PUT" | "PATCH" | "DELETE";

const MUTATIONS: HttpMethod[] = ["POST", "PUT", "PATCH", "DELETE"];

export interface CheckResult {
  allowed: boolean;
  reason?: string;
}

export async function check(
  method: HttpMethod,
  domain: string,
  action: string,
): Promise<CheckResult> {
  let policy: Policy;
  try {
    policy = await mba.getPolicy();
  } catch (err: any) {
    return { allowed: false, reason: `Impossible de récupérer la policy MCP : ${err.message}` };
  }

  // Mode read-only global : bloque toutes les mutations
  if (policy.read_only && MUTATIONS.includes(method)) {
    return {
      allowed: false,
      reason: "Le serveur MCP est en mode read-only. Aucune modification n'est autorisée.",
    };
  }

  // Si c'est une lecture, toujours OK
  if (method === "GET") {
    return { allowed: true };
  }

  // Vérifie la restriction spécifique au domaine
  const domainRestrictions = policy.restrictions[domain] || {};
  const allowed = domainRestrictions[action] !== false; // true par défaut

  if (!allowed) {
    return {
      allowed: false,
      reason: `Action '${action}' sur '${domain}' désactivée par la policy '${policy.name}'.`,
    };
  }

  return { allowed: true };
}
