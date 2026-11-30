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
});
