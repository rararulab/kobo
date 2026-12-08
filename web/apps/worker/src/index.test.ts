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
