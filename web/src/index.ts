/// <reference types="@cloudflare/workers-types" />

export interface Env {
  ASSETS: Fetcher;
  KOBO_STATE?: KVNamespace;
  KOBO_INGEST_TOKEN?: string;
  KOBO_UPSTREAM_URL?: string;
  KOBO_UPSTREAM_TOKEN?: string;
}

interface NodeSummary {
  name: string;
  timestamp: number;
  state_dir?: string;
}

interface TelemetryPayload {
  node?: NodeSummary;
  ledger?: unknown;
  gateway?: unknown;
  self_upgrade?: unknown;
  events?: unknown[];
  usage?: unknown[];
  receipts?: unknown[];
}

const MAX_INGEST_BYTES = 2 * 1024 * 1024;
const NODES_INDEX_KEY = "kobo:nodes:index";
const SNAPSHOT_PREFIX = "kobo:snapshot:";

function json(body: unknown, status = 200): Response {
  return new Response(`${JSON.stringify(body)}\n`, {
    status,
    headers: {
      "content-type": "application/json; charset=utf-8",
      "cache-control": "no-store",
      "x-kobo-edge": "cloudflare-worker",
    },
  });
}

function timingSafeEqualStr(a: string, b: string): boolean {
  const enc = new TextEncoder();
  const ab = enc.encode(a);
  const bb = enc.encode(b);
  if (ab.byteLength !== bb.byteLength) return false;
  return crypto.subtle.timingSafeEqual(ab, bb);
}

function verifyBearer(req: Request, expected: string | undefined): boolean {
  if (!expected || expected.length === 0) return false;
  const auth = req.headers.get("authorization") ?? "";
  if (!auth.startsWith("Bearer ")) return false;
  return timingSafeEqualStr(auth.slice(7), expected);
}

function emptyTelemetry(nodeName: string): TelemetryPayload {
  return {
    node: { name: nodeName, timestamp: Math.floor(Date.now() / 1000), state_dir: ".factory" },
    ledger: { version: 1, projects: [], tickets: [], gates: [], incidents: [], research: [], knowledge: [], releases: [] },
    gateway: { version: 1, default_magpie_endpoint: "", profiles: [], groups: [] },
    self_upgrade: { consecutive_failures: 0, frozen: false, upgrades_succeeded: 0, upgrades_rolled_back: 0, last_good_sha: "" },
    events: [],
    usage: [],
    receipts: [],
  };
}

async function handleIngest(request: Request, env: Env): Promise<Response> {
  if (!verifyBearer(request, env.KOBO_INGEST_TOKEN)) {
    return json({ error: "unauthorized: set KOBO_INGEST_TOKEN secret and pass Bearer header" }, 401);
  }
  if (!env.KOBO_STATE) {
    return json({ error: "KOBO_STATE KV namespace not bound in wrangler.jsonc" }, 503);
  }
  const contentLen = Number(request.headers.get("content-length") ?? "0");
  if (contentLen > MAX_INGEST_BYTES) {
    return json({ error: "payload too large" }, 413);
  }

  const raw = await request.text();
  if (raw.length > MAX_INGEST_BYTES) {
    return json({ error: "payload too large" }, 413);
  }

  let parsed: TelemetryPayload;
  try {
    parsed = JSON.parse(raw) as TelemetryPayload;
  } catch {
    return json({ error: "invalid json payload" }, 400);
  }

  const nodeName = parsed.node?.name?.trim() || "default";
  const ts = parsed.node?.timestamp ?? Math.floor(Date.now() / 1000);

  await env.KOBO_STATE.put(`${SNAPSHOT_PREFIX}${nodeName}`, raw, { expirationTtl: 60 * 60 * 24 * 7 });

  const existing = (await env.KOBO_STATE.get<NodeSummary[]>(NODES_INDEX_KEY, "json")) ?? [];
  const next = existing.filter((n) => n.name !== nodeName);
  next.unshift({ name: nodeName, timestamp: ts, state_dir: parsed.node?.state_dir });
  await env.KOBO_STATE.put(NODES_INDEX_KEY, JSON.stringify(next.slice(0, 32)));

  console.log(JSON.stringify({ event: "kobo.telemetry_ingested", node: nodeName, bytes: raw.length, timestamp: ts }));
  return json({ ok: true, node: nodeName, timestamp: ts }, 200);
}

async function handleNodes(env: Env): Promise<Response> {
  if (env.KOBO_STATE) {
    const nodes = (await env.KOBO_STATE.get<NodeSummary[]>(NODES_INDEX_KEY, "json")) ?? [];
    return json({ nodes });
  }
  if (env.KOBO_UPSTREAM_URL) {
    return json({ nodes: [{ name: "upstream", timestamp: Math.floor(Date.now() / 1000) }] });
  }
  return json({ nodes: [] });
}

async function handleTelemetryGet(request: Request, env: Env): Promise<Response> {
  const url = new URL(request.url);
  const requestedNode = url.searchParams.get("node")?.trim() ?? "";

  if (env.KOBO_UPSTREAM_URL) {
    const upstream = `${env.KOBO_UPSTREAM_URL.replace(/\/$/, "")}/api/v1/telemetry`;
    const headers = new Headers({ accept: "application/json" });
    if (env.KOBO_UPSTREAM_TOKEN) headers.set("authorization", `Bearer ${env.KOBO_UPSTREAM_TOKEN}`);
    const res = await fetch(upstream, { headers });
    return new Response(res.body, {
      status: res.status,
      headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
    });
  }

  if (env.KOBO_STATE) {
    let targetNode = requestedNode;
    if (!targetNode) {
      const nodes = (await env.KOBO_STATE.get<NodeSummary[]>(NODES_INDEX_KEY, "json")) ?? [];
      targetNode = nodes[0]?.name ?? "";
    }
    if (targetNode) {
      const raw = await env.KOBO_STATE.get(`${SNAPSHOT_PREFIX}${targetNode}`);
      if (raw) {
        return new Response(raw, {
          status: 200,
          headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
        });
      }
    }
  }

  return json(emptyTelemetry(requestedNode || "awaiting-node-push"));
}

async function proxyMutation(request: Request, env: Env, pathname: string): Promise<Response> {
  if (!env.KOBO_UPSTREAM_URL) {
    return json(
      { error: "Read-only KV snapshot mode. Set KOBO_UPSTREAM_URL (e.g. Cloudflare Tunnel to kobo serve) to enable remote mutations." },
      503,
    );
  }
  const upstream = `${env.KOBO_UPSTREAM_URL.replace(/\/$/, "")}${pathname}`;
  const headers = new Headers({ "content-type": "application/json" });
  if (env.KOBO_UPSTREAM_TOKEN) headers.set("authorization", `Bearer ${env.KOBO_UPSTREAM_TOKEN}`);
  const res = await fetch(upstream, { method: "POST", headers, body: request.body });
  return new Response(res.body, {
    status: res.status,
    headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
  });
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    try {
      const url = new URL(request.url);
      const path = url.pathname;

      if (request.method === "GET" && path === "/healthz") {
        return json({ status: "ok", service: "kobo-control-plane" });
      }
      if (request.method === "POST" && path === "/api/v1/ingest") {
        return await handleIngest(request, env);
      }
      if (request.method === "GET" && path === "/api/v1/nodes") {
        return await handleNodes(env);
      }
      if (request.method === "GET" && path === "/api/v1/telemetry") {
        return await handleTelemetryGet(request, env);
      }
      if (request.method === "POST" && (path === "/api/v1/intake" || path === "/api/v1/tickets" || path === "/api/v1/gates/resolve")) {
        return await proxyMutation(request, env, path);
      }

      return await env.ASSETS.fetch(request);
    } catch (err) {
      const message = err instanceof Error ? err.message : "internal error";
      console.error(JSON.stringify({ event: "kobo.worker_error", message }));
      return json({ error: message }, 500);
    }
  },
} satisfies ExportedHandler<Env>;
