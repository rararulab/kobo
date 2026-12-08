import { describe, expect, test } from "bun:test";
import type { AgentConnectProfile, AgentConnectReport } from "./agent-connect";
import {
  AGENT_TILES,
  agentDisplayName,
  agentLoginCommand,
  agentRowRank,
  agentStatusLine,
  credentialErrorText,
  credentialValueError,
  filterAgentTiles,
  formatRecoverIn,
  isTileConfigured,
  selectAgentCounts,
} from "./agent-credentials";
import { KoboClient } from "./client";

const entry = (over: Partial<AgentConnectProfile>): AgentConnectProfile => ({
  id: "codex-impl",
  kind: "codex",
  bin: "codex",
  binary: true,
  secret_name: "kobo-agent-codex-impl",
  secret: "unknown",
  home: "agent-home",
  home_login: false,
  credentials: "unknown",
  state: "unknown",
  ...over,
});
const report = (...profiles: AgentConnectProfile[]): AgentConnectReport => ({
  checked_at: 1,
  in_cluster: true,
  shared_secret: "kobo-agent-env",
  profiles,
});
const tile = (id: string) => {
  const t = AGENT_TILES.find((x) => x.id === id);
  if (!t) throw new Error(id);
  return t;
};

describe("agent credential helpers", () => {
  test("only allowlisted keys appear on tiles", () => {
    const keys = AGENT_TILES.flatMap((t) => (t.key ? [t.key] : []));
    expect(keys.sort()).toEqual(
      ["ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "CODEX_API_KEY", "GEMINI_API_KEY"].sort(),
    );
  });

  test("search matches name, sub line and kind", () => {
    expect(filterAgentTiles(AGENT_TILES, "").length).toBe(AGENT_TILES.length);
    expect(filterAgentTiles(AGENT_TILES, "codex").map((t) => t.id)).toEqual([
      "chatgpt-sub",
      "openai",
    ]);
    expect(filterAgentTiles(AGENT_TILES, "GEMINI").length).toBe(2);
  });

  test("a tile is configured by a saved key or, login-only, a home login", () => {
    const r = report(entry({ set_keys: ["CODEX_API_KEY"] }));
    expect(isTileConfigured(tile("openai"), r)).toBe(true);
    expect(isTileConfigured(tile("chatgpt-sub"), r)).toBe(false);
    expect(isTileConfigured(tile("chatgpt-sub"), report(entry({ credentials: "home" })))).toBe(
      true,
    );
    expect(isTileConfigured(tile("anthropic"), r)).toBe(false);
    expect(isTileConfigured(tile("openai"), null)).toBe(false);
  });

  test("values are one printable token, like the server checks", () => {
    expect(credentialValueError("sk-proj-abc_123")).toBeNull();
    expect(credentialValueError("")).not.toBeNull();
    expect(credentialValueError("sk x")).not.toBeNull();
    expect(credentialValueError("sk\n")).not.toBeNull();
    expect(credentialValueError("k".repeat(2049))).not.toBeNull();
  });

  test("status line: plain words, cooldown in hours", () => {
    const p = { kind: "codex", enabled: true, cooldown_until: 0, unavailable_reason: "" };
    const ok = { label: "已接入", tone: "live", reason: "", hint: "" } as const;
    expect(agentStatusLine(p, ok, 100).text).toBe("已接入 · 可用");
    expect(agentStatusLine({ ...p, cooldown_until: 100 + 2.5 * 3600 }, ok, 100).text).toBe(
      "冷却中 · 3 小时后恢复",
    );
    expect(agentStatusLine({ ...p, enabled: false }, ok, 100).tone).toBe("off");
    expect(agentStatusLine(p, { ...ok, label: "未接入", tone: "danger" }, 100).text).toBe(
      "未接入 · 点「接入」",
    );
    const noLogin = {
      label: "未接入",
      tone: "danger",
      reason: "还没登录：auth: x",
      hint: "",
    } as const;
    expect(agentStatusLine(p, noLogin, 100).text).toBe("未接入 · 还没登录，点「接入」");
    const authNoReport = { ...p, unavailable_reason: "auth: Not logged in" };
    expect(agentStatusLine(authNoReport, null, 100).text).toBe("未接入 · 还没登录，点「接入」");
    expect(agentStatusLine(p, null, 100).text).toBe("就绪 · 可用");
    expect(formatRecoverIn(90)).toBe("2 分钟后恢复");
    expect(formatRecoverIn(5)).toBe("5 秒后恢复");
  });

  test("display name is brand and role; the id stays secondary", () => {
    expect(agentDisplayName({ id: "claude-impl", kind: "claude" })).toBe("Claude · 开发");
    expect(agentDisplayName({ id: "codex-impl", kind: "codex" })).toBe("Codex · 开发");
    expect(agentDisplayName({ id: "gemini-plan", kind: "gemini" })).toBe("Gemini · 规划/评审");
    expect(agentDisplayName({ id: "codex-review", kind: "codex" })).toBe("Codex");
  });

  test("rows sort usable first and unsupported last", () => {
    const line = (tone: "live" | "warn" | "danger" | "off") => ({ tone, text: "" });
    const ranks = [
      agentRowRank({ kind: "agy" }, line("off")),
      agentRowRank({ kind: "claude" }, line("danger")),
      agentRowRank({ kind: "codex" }, line("live")),
      agentRowRank({ kind: "gemini" }, line("warn")),
    ];
    expect(ranks).toEqual([4, 2, 0, 1]);
  });

  test("counts: auth failures and agy are not connected; stale missing is ignored", () => {
    const prof = (id: string, kind: string, unavailable_reason = "") => ({
      id,
      kind,
      bin: kind,
      model: "",
      approval_mode: "",
      print_timeout: "",
      cooldown_secs: 0,
      cooldown_until: 0,
      unavailable_reason,
      enabled: true,
    });
    const gw = {
      profiles: [
        prof("agy-impl", "agy"),
        prof("claude-impl", "claude", "auth: Not logged in"),
        prof("codex-impl", "codex", "other: 401 Unauthorized"),
      ],
    };
    const rep = report(
      entry({ id: "claude-impl", kind: "claude", bin: "claude" }),
      entry({ id: "codex-impl" }),
      entry({ id: "agy-impl", kind: "agy", bin: "agy", binary: false }),
    );
    expect(selectAgentCounts(gw, rep, 100)).toEqual({ enabled: 3, connected: 0, available: 0 });
    const stale = { profiles: [prof("gemini-impl", "gemini", "missing: agent binary not found")] };
    const gem = report(entry({ id: "gemini-impl", kind: "gemini", bin: "gemini" }));
    expect(selectAgentCounts(stale, gem, 100)).toEqual({ enabled: 1, connected: 1, available: 1 });
    expect(selectAgentCounts(stale, null, 100)).toEqual({ enabled: 1, connected: 0, available: 0 });
  });

  test("login command and error names", () => {
    expect(agentLoginCommand("claude-b")).toContain("agent login claude-b");
    expect(credentialErrorText(new Error("Forbidden"))).toContain("权限");
    expect(credentialErrorText(new Error("Weird"))).toBe("保存失败：Weird");
  });

  test("client posts set and clear to the credential route", async () => {
    const calls: { url: string; body: string }[] = [];
    const client = new KoboClient({
      bearerToken: "t",
      fetchImpl: (async (url: string, init?: RequestInit) => {
        calls.push({ url, body: String(init?.body) });
        return new Response(JSON.stringify({ ok: true }), { status: 200 });
      }) as typeof fetch,
    });
    await client.setAgentCredential({ profile_id: "codex-impl", key: "CODEX_API_KEY", value: "v" });
    await client.clearAgentCredential({ profile_id: "codex-impl", key: "CODEX_API_KEY" });
    expect(calls.map((c) => c.url)).toEqual([
      "/api/v1/agents/credentials",
      "/api/v1/agents/credentials",
    ]);
    expect(JSON.parse(calls[0]?.body ?? "{}").action).toBe("set");
    expect(JSON.parse(calls[1]?.body ?? "{}")).toEqual({
      profile_id: "codex-impl",
      key: "CODEX_API_KEY",
      action: "clear",
    });
  });
});
