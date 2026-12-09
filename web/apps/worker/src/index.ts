/// <reference types="@cloudflare/workers-types" />

import { type NodeSummary, type TelemetrySnapshot, createEmptyTelemetry } from "@kobo/sdk";
import {
  type SessionUser,
  buildClearOAuthStateCookie,
  buildClearSessionCookie,
  buildOAuthStateCookie,
  buildSessionCookie,
  getOAuthStateCookie,
  getSessionCookie,
  isAllowedGitHubUser,
  randomHex,
  signSessionToken,
  verifySessionToken,
} from "./auth";

export interface Env {
  ASSETS: Fetcher;
  KOBO_STATE?: KVNamespace;
  KOBO_INGEST_TOKEN?: string;
  KOBO_UPSTREAM_URL?: string;
  KOBO_UPSTREAM_TOKEN?: string;
  GITHUB_CLIENT_ID?: string;
  GITHUB_CLIENT_SECRET?: string;
  KOBO_SESSION_SECRET?: string;
  KOBO_ALLOWED_GITHUB_USERS?: string;
  AUTH_LIMIT?: RateLimit;
}

const MAX_INGEST_BYTES = 2 * 1024 * 1024;
const NODES_INDEX_KEY = "kobo:nodes:index";
const SNAPSHOT_PREFIX = "kobo:snapshot:";

function json(body: unknown, status = 200, extraHeaders?: HeadersInit): Response {
  const headers = new Headers(extraHeaders);
  headers.set("content-type", "application/json; charset=utf-8");
  headers.set("cache-control", "no-store");
  headers.set("x-kobo-edge", "cloudflare-worker");
  return new Response(`${JSON.stringify(body)}\n`, { status, headers });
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

function isOAuthConfigured(env: Env): boolean {
  return Boolean(
    env.GITHUB_CLIENT_ID &&
      env.GITHUB_CLIENT_SECRET &&
      env.KOBO_SESSION_SECRET &&
      env.KOBO_ALLOWED_GITHUB_USERS,
  );
}

async function resolveAuthenticatedUser(request: Request, env: Env): Promise<SessionUser | null> {
  if (!env.KOBO_SESSION_SECRET) return null;
  const user = await verifySessionToken(getSessionCookie(request), env.KOBO_SESSION_SECRET);
  if (!user) return null;
  if (!isAllowedGitHubUser(user.login, env.KOBO_ALLOWED_GITHUB_USERS)) return null;
  return user;
}

function handleAuthLogin(request: Request, env: Env): Response {
  const url = new URL(request.url);
  if (!isOAuthConfigured(env)) {
    return json(
      {
        error:
          "GitHub OAuth secrets (GITHUB_CLIENT_ID, GITHUB_CLIENT_SECRET, KOBO_SESSION_SECRET) are not configured on this Worker.",
      },
      503,
    );
  }
  const state = randomHex(24);
  const redirectUri = `${url.origin}/auth/callback`;
  const ghUrl = new URL("https://github.com/login/oauth/authorize");
  ghUrl.searchParams.set("client_id", env.GITHUB_CLIENT_ID ?? "");
  ghUrl.searchParams.set("redirect_uri", redirectUri);
  ghUrl.searchParams.set("scope", "read:user");
  ghUrl.searchParams.set("state", state);

  const secure = url.protocol === "https:";
  return new Response(null, {
    status: 302,
    headers: {
      location: ghUrl.toString(),
      "set-cookie": buildOAuthStateCookie(state, secure),
      "cache-control": "no-store",
    },
  });
}

async function handleAuthCallback(request: Request, env: Env): Promise<Response> {
  const url = new URL(request.url);
  const secure = url.protocol === "https:";
  if (!isOAuthConfigured(env)) return json({ error: "GitHub OAuth is not configured" }, 503);

  const code = url.searchParams.get("code") ?? "";
  const state = url.searchParams.get("state") ?? "";
  const expectedState = getOAuthStateCookie(request) ?? "";
  if (!code || !state || !expectedState || !timingSafeEqualStr(state, expectedState)) {
    return json({ error: "invalid or expired OAuth state" }, 400);
  }

  const tokenRes = await fetch("https://github.com/login/oauth/access_token", {
    method: "POST",
    headers: {
      accept: "application/json",
      "content-type": "application/json",
      "user-agent": "kobo-control-plane",
    },
    body: JSON.stringify({
      client_id: env.GITHUB_CLIENT_ID,
      client_secret: env.GITHUB_CLIENT_SECRET,
      code,
      redirect_uri: `${url.origin}/auth/callback`,
    }),
  });
  const tokenJson = (await tokenRes.json()) as { access_token?: string; error?: string };
  if (!tokenRes.ok || !tokenJson.access_token) {
    return json(
      { error: `GitHub token exchange failed: ${tokenJson.error ?? tokenRes.status}` },
      401,
    );
  }

  const userRes = await fetch("https://api.github.com/user", {
    headers: {
      authorization: `Bearer ${tokenJson.access_token}`,
      accept: "application/vnd.github+json",
      "user-agent": "kobo-control-plane",
    },
  });
  if (!userRes.ok) return json({ error: "Failed to fetch GitHub user profile" }, 401);

  const ghUser = (await userRes.json()) as { login?: string; name?: string; avatar_url?: string };
  const login = ghUser.login ?? "";
  if (!isAllowedGitHubUser(login, env.KOBO_ALLOWED_GITHUB_USERS)) {
    console.warn(JSON.stringify({ event: "kobo.auth_denied", login }));
    const page = await servePage(new Request(new URL("/denied", url)), env);
    const headers = new Headers(page.headers);
    headers.set("cache-control", "no-store");
    headers.append("set-cookie", buildClearOAuthStateCookie(secure));
    return new Response(page.body, { status: 403, headers });
  }

  const sessionToken = await signSessionToken(
    { login, name: ghUser.name ?? login, avatar_url: ghUser.avatar_url ?? "" },
    env.KOBO_SESSION_SECRET ?? "",
  );
  console.log(JSON.stringify({ event: "kobo.auth_login", login }));

  const headers = new Headers({ location: "/", "cache-control": "no-store" });
  headers.append("set-cookie", buildSessionCookie(sessionToken, secure));
  headers.append("set-cookie", buildClearOAuthStateCookie(secure));
  return new Response(null, { status: 302, headers });
}

function handleAuthLogout(request: Request): Response {
  const secure = new URL(request.url).protocol === "https:";
  return new Response(null, {
    status: 302,
    headers: {
      location: "/",
      "set-cookie": buildClearSessionCookie(secure),
      "cache-control": "no-store",
    },
  });
}

async function handleAuthMe(request: Request, env: Env): Promise<Response> {
  const user = await resolveAuthenticatedUser(request, env);
  return json({
    authenticated: Boolean(user),
    oauth_configured: isOAuthConfigured(env),
    mode: "github-oauth",
    user: user ? { login: user.login, name: user.name, avatar_url: user.avatar_url } : null,
  });
}

async function handleIngest(request: Request, env: Env): Promise<Response> {
  if (!verifyBearer(request, env.KOBO_INGEST_TOKEN)) {
    return json(
      { error: "unauthorized: set KOBO_INGEST_TOKEN secret and pass Bearer header" },
      401,
    );
  }
  if (!env.KOBO_STATE) return json({ error: "KOBO_STATE KV namespace not bound" }, 503);

  const contentLen = Number(request.headers.get("content-length") ?? "0");
  if (contentLen > MAX_INGEST_BYTES) return json({ error: "payload too large" }, 413);

  const raw = await request.text();
  if (raw.length > MAX_INGEST_BYTES) return json({ error: "payload too large" }, 413);

  let parsed: Partial<TelemetrySnapshot>;
  try {
    parsed = JSON.parse(raw) as Partial<TelemetrySnapshot>;
  } catch {
    return json({ error: "invalid json payload" }, 400);
  }

  const nodeName = parsed.node?.name?.trim() || "default";
  const ts = parsed.node?.timestamp ?? Math.floor(Date.now() / 1000);

  await env.KOBO_STATE.put(`${SNAPSHOT_PREFIX}${nodeName}`, raw, {
    expirationTtl: 60 * 60 * 24 * 7,
  });
  const existing = (await env.KOBO_STATE.get<NodeSummary[]>(NODES_INDEX_KEY, "json")) ?? [];
  const next = existing.filter((n) => n.name !== nodeName);
  next.unshift({ name: nodeName, timestamp: ts, state_dir: parsed.node?.state_dir });
  await env.KOBO_STATE.put(NODES_INDEX_KEY, JSON.stringify(next.slice(0, 32)));

  console.log(
    JSON.stringify({
      event: "kobo.telemetry_ingested",
      node: nodeName,
      bytes: raw.length,
      timestamp: ts,
    }),
  );
  return json({ ok: true, node: nodeName, timestamp: ts });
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

  // Live from kobo serve when the tunnel is up; otherwise the node's last pushed snapshot, marked
  // as such, so an origin outage (530) degrades to read-only instead of an error page.
  let fallbackReason = "";
  if (env.KOBO_UPSTREAM_URL) {
    const upstream = `${env.KOBO_UPSTREAM_URL.replace(/\/$/, "")}/api/v1/telemetry`;
    const headers = new Headers({ accept: "application/json" });
    if (env.KOBO_UPSTREAM_TOKEN) headers.set("authorization", `Bearer ${env.KOBO_UPSTREAM_TOKEN}`);
    try {
      const res = await fetch(upstream, { headers, signal: AbortSignal.timeout(8000) });
      if (res.ok) {
        return new Response(res.body, {
          status: res.status,
          headers: {
            "content-type": "application/json; charset=utf-8",
            "cache-control": "no-store",
          },
        });
      }
      fallbackReason = `live API returned ${res.status}`;
    } catch (err) {
      fallbackReason = `live API unreachable (${err instanceof Error ? err.name : "error"})`;
    }
    console.error(JSON.stringify({ event: "kobo.upstream_fallback", reason: fallbackReason }));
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
        const body = fallbackReason
          ? JSON.stringify({
              ...JSON.parse(raw),
              source: { mode: "snapshot", reason: fallbackReason },
            })
          : raw;
        return new Response(body, {
          status: 200,
          headers: {
            "content-type": "application/json; charset=utf-8",
            "cache-control": "no-store",
          },
        });
      }
    }
  }

  return json(
    createEmptyTelemetry(requestedNode || "awaiting-node-push", Math.floor(Date.now() / 1000)),
  );
}

const MUTATION_PATHS = new Set([
  "/api/v1/projects/description",
  "/api/v1/intake",
  "/api/v1/tickets",
  "/api/v1/tickets/comment",
  "/api/v1/tickets/actions",
  "/api/v1/gates/resolve",
  "/api/v1/loop/trigger",
  "/api/v1/agents/credentials",
  "/api/v1/agents/enabled",
  "/api/v1/agents/login",
]);

const ACTOR_PATHS = new Set([
  "/api/v1/projects/description",
  "/api/v1/tickets/comment",
  "/api/v1/tickets/actions",
  "/api/v1/intake",
  "/api/v1/agents/credentials",
  "/api/v1/agents/enabled",
  "/api/v1/agents/login",
]);

/** Comments and planner requests are attributed to the signed-in GitHub user, never the client. */
async function mutationBody(request: Request, pathname: string, login: string): Promise<string> {
  const raw = await request.text();
  if (!ACTOR_PATHS.has(pathname)) return raw;
  try {
    return JSON.stringify({ ...(JSON.parse(raw) as object), actor: login });
  } catch {
    return raw;
  }
}

async function proxyMutation(
  request: Request,
  env: Env,
  pathname: string,
  login: string,
): Promise<Response> {
  if (!env.KOBO_UPSTREAM_URL) {
    return json(
      {
        error:
          "Read-only KV snapshot mode. Set KOBO_UPSTREAM_URL (Cloudflare Tunnel to kobo serve) to enable remote mutations.",
      },
      503,
    );
  }
  const upstream = `${env.KOBO_UPSTREAM_URL.replace(/\/$/, "")}${pathname}`;
  const headers = new Headers({ "content-type": "application/json" });
  if (env.KOBO_UPSTREAM_TOKEN) headers.set("authorization", `Bearer ${env.KOBO_UPSTREAM_TOKEN}`);
  const body = await mutationBody(request, pathname, login);
  const res = await fetch(upstream, { method: "POST", headers, body });
  return new Response(res.body, {
    status: res.status,
    headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
  });
}

/** Reads passed on with their query string. */
const QUERY_READS = new Set(["/api/v1/spend", "/api/v1/intake", "/api/v1/runs/steps"]);
const TICKET_DETAIL = /^\/api\/v1\/tickets\/[A-Za-z0-9_-]{1,64}$/;

/** Read-only pass-through for per-ticket detail (live from kobo serve, never cached). */
async function proxyGet(env: Env, pathname: string): Promise<Response> {
  if (!env.KOBO_UPSTREAM_URL) return json({ error: "no upstream configured" }, 503);
  const headers = new Headers();
  if (env.KOBO_UPSTREAM_TOKEN) headers.set("authorization", `Bearer ${env.KOBO_UPSTREAM_TOKEN}`);
  const res = await fetch(`${env.KOBO_UPSTREAM_URL.replace(/\/$/, "")}${pathname}`, { headers });
  return new Response(res.body, {
    status: res.status,
    headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" },
  });
}

/** Live ledger events (Server-Sent Events) from kobo serve, streamed through unbuffered. */
async function proxyStream(request: Request, env: Env): Promise<Response> {
  if (!env.KOBO_UPSTREAM_URL) return json({ error: "no upstream configured" }, 503);
  const headers = new Headers({ accept: "text/event-stream" });
  if (env.KOBO_UPSTREAM_TOKEN) headers.set("authorization", `Bearer ${env.KOBO_UPSTREAM_TOKEN}`);
  const lastId = request.headers.get("last-event-id");
  if (lastId) headers.set("last-event-id", lastId);
  const res = await fetch(`${env.KOBO_UPSTREAM_URL.replace(/\/$/, "")}/api/v1/stream`, {
    headers,
    signal: request.signal,
  });
  return new Response(res.body, {
    status: res.status,
    headers: { "content-type": "text/event-stream", "cache-control": "no-store" },
  });
}

/** A page or static file from the console build. Cloudflare copies the CSP nonce onto the bot-check
 *  script it injects; cloudflareinsights.com is Cloudflare Web Analytics. */
async function servePage(request: Request, env: Env): Promise<Response> {
  const asset = await env.ASSETS.fetch(request);
  const headers = new Headers(asset.headers);
  headers.set("strict-transport-security", "max-age=31536000");
  headers.set("x-content-type-options", "nosniff");
  headers.set("referrer-policy", "strict-origin-when-cross-origin");
  headers.set(
    "content-security-policy",
    [
      "default-src 'self'",
      `script-src 'self' 'nonce-${randomHex(16)}' https://static.cloudflareinsights.com`,
      "style-src 'self' 'unsafe-inline'",
      "img-src 'self' data:",
      "connect-src 'self' https://cloudflareinsights.com",
      "object-src 'none'",
      "base-uri 'none'",
      "form-action 'self'",
      "frame-ancestors 'none'",
    ].join("; "),
  );
  return new Response(asset.body, { status: asset.status, headers });
}

/** Public requests to the API origin's own hostname pass through here too (see `routes` in
 *  wrangler.jsonc). Only the health probe and the token-protected API are reachable; this Worker's
 *  own fetches to that hostname go straight to the origin. */
function guardOrigin(request: Request, path: string): Promise<Response> | Response {
  if (path === "/healthz" || path.startsWith("/api/")) return fetch(request);
  return json({ error: "not found" }, 404);
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    try {
      const url = new URL(request.url);
      const path = url.pathname;

      // `cf-ray` is absent in local dev, which has no HTTPS to go to.
      if (url.protocol === "http:" && request.headers.has("cf-ray")) {
        url.protocol = "https:";
        return new Response(null, { status: 308, headers: { location: url.toString() } });
      }
      if (env.KOBO_UPSTREAM_URL && url.hostname === new URL(env.KOBO_UPSTREAM_URL).hostname) {
        return await guardOrigin(request, path);
      }

      // Public health probe & machine-to-machine Bearer-authenticated ingest
      if (request.method === "GET" && path === "/healthz") {
        return json({ status: "ok", service: "kobo-control-plane", auth: "github-oauth" });
      }
      if (request.method === "POST" && path === "/api/v1/ingest") {
        return await handleIngest(request, env);
      }

      // GitHub OAuth endpoints
      if (path === "/auth/login" || path === "/auth/callback") {
        const ip = request.headers.get("cf-connecting-ip") ?? "";
        if (env.AUTH_LIMIT && !(await env.AUTH_LIMIT.limit({ key: ip })).success) {
          return json({ error: "too many sign-in attempts, try again in a minute" }, 429);
        }
      }
      if (request.method === "GET" && path === "/auth/login") return handleAuthLogin(request, env);
      if (request.method === "GET" && path === "/auth/callback")
        return await handleAuthCallback(request, env);
      if ((request.method === "GET" || request.method === "POST") && path === "/auth/logout") {
        return handleAuthLogout(request);
      }
      if (request.method === "GET" && path === "/auth/me") return await handleAuthMe(request, env);

      // Fail-closed auth gate on ALL protected /api/* routes
      if (path.startsWith("/api/")) {
        const user = await resolveAuthenticatedUser(request, env);
        if (!user) {
          return json(
            {
              error: isOAuthConfigured(env)
                ? "authentication required"
                : "GitHub OAuth not configured",
            },
            isOAuthConfigured(env) ? 401 : 503,
          );
        }
        if (request.method === "GET" && path === "/api/v1/nodes") return await handleNodes(env);
        if (request.method === "GET" && path === "/api/v1/telemetry") {
          return await handleTelemetryGet(request, env);
        }
        if (request.method === "GET" && TICKET_DETAIL.test(path)) return await proxyGet(env, path);
        if (request.method === "GET" && QUERY_READS.has(path)) {
          return await proxyGet(env, `${path}${url.search}`);
        }
        if (request.method === "GET" && path === "/api/v1/stream") {
          return await proxyStream(request, env);
        }
        // SameSite cookies still travel from sibling crownni.com sites, so check the origin as well.
        const origin = request.headers.get("origin");
        if (request.method === "POST" && origin && origin !== url.origin) {
          return json({ error: "cross-origin request refused" }, 403);
        }
        if (request.method === "POST" && MUTATION_PATHS.has(path)) {
          return await proxyMutation(request, env, path, user.login);
        }
        return json({ error: "not found" }, 404);
      }

      return await servePage(request, env);
    } catch (err) {
      const message = err instanceof Error ? err.message : "internal error";
      console.error(JSON.stringify({ event: "kobo.worker_error", message }));
      return json({ error: message }, 500);
    }
  },
} satisfies ExportedHandler<Env>;
