import { describe, expect, test } from "bun:test";
import { isAllowedGitHubUser, parseCookies, signSessionToken, verifySessionToken } from "./auth";

describe("@kobo/worker auth", () => {
  const secret = "test-session-secret-0123456789abcdef";

  test("signs and verifies HMAC-SHA256 session tokens and rejects tampering or expiry", async () => {
    const now = 1_700_000_000;
    const token = await signSessionToken(
      { login: "crrow", name: "Ryan", avatar_url: "https://avatars.githubusercontent.com/u/1" },
      secret,
      now,
    );

    const verified = await verifySessionToken(token, secret, now + 60);
    expect(verified?.login).toBe("crrow");

    // Tampered token must fail closed
    const tampered = `${token.slice(0, -2)}AA`;
    expect(await verifySessionToken(tampered, secret, now + 60)).toBeNull();

    // Expired token must fail closed
    expect(await verifySessionToken(token, secret, now + 60 * 60 * 24 * 8)).toBeNull();

    // Wrong secret must fail closed
    expect(await verifySessionToken(token, "wrong-secret", now + 60)).toBeNull();
  });

  test("enforces exact case-insensitive GitHub allowlist", () => {
    expect(isAllowedGitHubUser("crrow", "crrow,crrowbot")).toBe(true);
    expect(isAllowedGitHubUser("CRROW", "crrow, crrowbot")).toBe(true);
    expect(isAllowedGitHubUser("stranger", "crrow,crrowbot")).toBe(false);
    expect(isAllowedGitHubUser("crrow", "")).toBe(false);
  });

  test("parses cookie headers safely", () => {
    const cookies = parseCookies("a=1; kobo_session=abc.def; b=hello%20world");
    expect(cookies.kobo_session).toBe("abc.def");
    expect(cookies.b).toBe("hello world");
  });
});
