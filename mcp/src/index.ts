#!/usr/bin/env node
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { createServer } from "http";
import { mba } from "./mba-client.js";
import { handleTool, tools } from "./tools.js";

const server = new Server(
  {
    name: "mba-mcp-server",
    version: "1.0.0",
  },
  {
    capabilities: {
      tools: {},
    },
  }
);

server.setRequestHandler(ListToolsRequestSchema, async () => {
  return { tools };
});

server.setRequestHandler(CallToolRequestSchema, async (request) => {
  try {
    const result = await handleTool(request.params.name, request.params.arguments ?? {});
    return result;
  } catch (err: any) {
    return {
      content: [
        {
          type: "text",
          text: `Erreur : ${err.message}`,
        },
      ],
      isError: true,
    };
  }
});

async function startStdio() {
  const transport = new StdioServerTransport();
  await server.connect(transport);
  console.error("MBA MCP Server démarré sur stdio");
}

async function startHttp(port: number, host: string) {
  const httpServer = createServer(async (req, res) => {
    res.setHeader("Access-Control-Allow-Origin", "*");
    res.setHeader("Access-Control-Allow-Methods", "POST, OPTIONS");
    res.setHeader("Access-Control-Allow-Headers", "Content-Type");

    if (req.method === "OPTIONS") {
      res.writeHead(204);
      res.end();
      return;
    }

    if (req.method !== "POST") {
      res.writeHead(405, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "Method not allowed" }));
      return;
    }

    let body = "";
    req.on("data", (chunk) => (body += chunk));
    req.on("end", async () => {
      try {
        const request = JSON.parse(body);
        if (request.method === "tools/list") {
          res.writeHead(200, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ tools }));
        } else if (request.method === "tools/call") {
          const result = await handleTool(request.params.name, request.params.arguments ?? {});
          res.writeHead(200, { "Content-Type": "application/json" });
          res.end(JSON.stringify(result));
        } else {
          res.writeHead(400, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ error: "Unknown method" }));
        }
      } catch (err: any) {
        res.writeHead(500, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: err.message }));
      }
    });
  });

  httpServer.listen(port, host, () => {
    console.error(`MBA MCP Server démarré sur http://${host}:${port}`);
  });
}

async function main() {
  let config: { port?: number; transport?: string; host?: string } = {};
  try {
    config = await mba.get("/mcp/config");
  } catch (err: any) {
    console.error("Impossible de lire la config, fallback stdio:", err.message);
  }

  const transport = config.transport || "stdio";
  const port = config.port || 3000;
  const host = config.host || "0.0.0.0";

  if (transport === "http") {
    await startHttp(port, host);
  } else {
    await startStdio();
  }
}

main().catch((err) => {
  console.error("Fatal:", err);
  process.exit(1);
});
