import { describe, expect, test } from "bun:test";
import { signSessionToken } from "./auth";
import worker, { type Env } from "./index";

describe("@kobo/worker routes", () => {
  const secret = "test-session-secret-0123456789abcdef";

  function makeEnv(overrides: Partial<Env> = {}): Env {
    return {
      ASSETS: {
        fetch: async () => new Response("asset-ok", { status: 200 }),
      } as unknown as Env["ASSETS"],
      GITHUB_CLIENT_ID: "gh-client",
      GITHUB_CLIENT_SECRET: "gh-secret",
      KOBO_SESSION_SECRET: secret,
      KOBO_ALLOWED_GITHUB_USERS: "crrow",
      ...overrides,
    };
  }

  test("plain HTTP is redirected to HTTPS, method and path kept", async () => {
    const res = await worker.fetch(
      new Request("http://kobo.crownni.com/privacy?a=1", { headers: { "cf-ray": "x" } }),
      makeEnv(),
    );
    expect(res.status).toBe(308);
    expect(res.headers.get("location")).toBe("https://kobo.crownni.com/privacy?a=1");
  });

  test("pages carry security headers and keep the asset status", async () => {
    const env = makeEnv({
      ASSETS: { fetch: async () => new Response("nope", { status: 404 }) } as unknown as Fetcher,
    });
    const res = await worker.fetch(new Request("https://kobo.crownni.com/nope"), env);
    expect(res.status).toBe(404);
    expect(res.headers.get("strict-transport-security")).toContain("max-age=");
    expect(res.headers.get("content-security-policy")).toContain("frame-ancestors 'none'");
  });

  test("the API origin's hostname exposes only /healthz and /api/*", async () => {
    const env = makeEnv({ KOBO_UPSTREAM_URL: "https://api-kobo.crownni.com" });
    const originalFetch = globalThis.fetch;
    globalThis.fetch = (async () => new Response("origin")) as unknown as typeof fetch;
    try {
      const status = async (path: string) =>
        (await worker.fetch(new Request(`https://api-kobo.crownni.com${path}`), env)).status;
      for (const path of ["/", "/?x", "/metrics", "/api/../metrics", "/auth/me"]) {
        expect(await status(path)).toBe(404);
      }
      expect(await status("/healthz")).toBe(200);
      expect(await status("/api/v1/telemetry")).toBe(200);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  test("a signed-in POST from another origin is refused", async () => {
    const token = await signSessionToken({ login: "crrow", name: "", avatar_url: "" }, secret);
    const post = (origin: string) =>
      worker.fetch(
        new Request("https://kobo.crownni.com/api/v1/loop/trigger", {
          method: "POST",
          headers: { cookie: `kobo_session=${token}`, origin },
        }),
        makeEnv(),
      );
    expect((await post("https://other.crownni.com")).status).toBe(403);
    expect((await post("https://kobo.crownni.com")).status).toBe(503); // past the check, no upstream
  });

  test("sign-in is rate limited", async () => {
    const env = makeEnv({ AUTH_LIMIT: { limit: async () => ({ success: false }) } });
    const res = await worker.fetch(new Request("https://kobo.crownni.com/auth/login"), env);
    expect(res.status).toBe(429);
  });

  test("POST /api/v1/loop/trigger requires auth and routes to proxyMutation", async () => {
    const env = makeEnv();

    const unauth = await worker.fetch(
      new Request("https://kobo.crownni.com/api/v1/loop/trigger", { method: "POST" }),
      env,
    );
    expect(unauth.status).toBe(401);

    const token = await signSessionToken(
      { login: "crrow", name: "Ryan", avatar_url: "" },
      secret,
      Math.floor(Date.now() / 1000),
    );
    const noUpstream = await worker.fetch(
      new Request("https://kobo.crownni.com/api/v1/loop/trigger", {
        method: "POST",
        headers: { cookie: `kobo_session=${token}` },
      }),
      env,
    );
    expect(noUpstream.status).toBe(503);
    const body = (await noUpstream.json()) as { error?: string };
    expect(body.error).toContain("KOBO_UPSTREAM_URL");
  });

  test("POST /api/v1/loop/trigger proxies to KOBO_UPSTREAM_URL with Bearer token", async () => {
    const token = await signSessionToken(
      { login: "crrow", name: "Ryan", avatar_url: "" },
      secret,
      Math.floor(Date.now() / 1000),
    );
    const env = makeEnv({
      KOBO_UPSTREAM_URL: "https://tunnel.kobo.example/",
      KOBO_UPSTREAM_TOKEN: "upstream-secret-tok",
    });

    let capturedUrl = "";
    let capturedMethod = "";
    let capturedAuth = "";
    const originalFetch = globalThis.fetch;
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      capturedUrl = typeof input === "string" ? input : input.toString();
      capturedMethod = init?.method ?? "GET";
      capturedAuth = new Headers(init?.headers).get("authorization") ?? "";
      return new Response('{"triggered":true,"note":"background kobo loop triggered"}\n', {
        status: 202,
        headers: { "content-type": "application/json" },
      });
    }) as typeof fetch;

    try {
      const res = await worker.fetch(
        new Request("https://kobo.crownni.com/api/v1/loop/trigger", {
          method: "POST",
          headers: { cookie: `kobo_session=${token}` },
        }),
        env,
      );
      expect(res.status).toBe(202);
      expect(capturedUrl).toBe("https://tunnel.kobo.example/api/v1/loop/trigger");
      expect(capturedMethod).toBe("POST");
      expect(capturedAuth).toBe("Bearer upstream-secret-tok");
      const body = (await res.json()) as { triggered?: boolean };
      expect(body.triggered).toBe(true);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  test("a project's requests and description reach the upstream, attributed to the user", async () => {
    const token = await signSessionToken(
      { login: "crrow", name: "Ryan", avatar_url: "" },
      secret,
      Math.floor(Date.now() / 1000),
    );
    const env = makeEnv({ KOBO_UPSTREAM_URL: "https://tunnel.kobo.example" });
    const headers = { cookie: `kobo_session=${token}` };
    const seen: [string, string][] = [];
    const originalFetch = globalThis.fetch;
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      seen.push([String(input), String(init?.body ?? "")]);
      return new Response("{}", { status: 200 });
    }) as typeof fetch;
    try {
      const base = "https://kobo.crownni.com/api/v1";
      await worker.fetch(new Request(`${base}/intake?project=P`, { headers }), env);
      await worker.fetch(
        new Request(`${base}/projects/description`, {
          method: "POST",
          headers,
          body: '{"project_id":"P","description":"d"}',
        }),
        env,
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
    expect(seen).toEqual([
      ["https://tunnel.kobo.example/api/v1/intake?project=P", ""],
      [
        "https://tunnel.kobo.example/api/v1/projects/description",
        '{"project_id":"P","description":"d","actor":"crrow"}',
      ],
    ]);
  });
});
