import { describe, expect, test } from "bun:test";
import type { AgentConnectProfile, AgentConnectReport } from "./agent-connect";
import {
  PROVIDER_SETUP,
  agentLoginCommand,
  agentStatusLine,
  credentialErrorText,
  credentialValueError,
  formatRecoverIn,
  selectAgentCounts,
  selectAgentProviders,
  selectProviderAlerts,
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

describe("agent credential helpers", () => {
  test("a pasted value finds its own key", () => {
    const keyFor = (kind: string, v: string) => PROVIDER_SETUP[kind]?.keyFor(v);
    expect(keyFor("claude", "sk-ant-api03-x")).toBe("ANTHROPIC_API_KEY");
    expect(keyFor("claude", "sk-ant-oat01-x")).toBe("CLAUDE_CODE_OAUTH_TOKEN");
    expect(keyFor("codex", "sk-proj-x")).toBe("CODEX_API_KEY");
    expect(keyFor("gemini", "AIza")).toBe("GEMINI_API_KEY");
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

  test("counts: auth failures and agy are not connected; stale missing is ignored", () => {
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
    expect(selectAgentCounts(gw, rep, 100)).toEqual({ enabled: 2, connected: 0, available: 0 });
    const stale = { profiles: [prof("gemini-impl", "gemini", "missing: agent binary not found")] };
    const gem = report(entry({ id: "gemini-impl", kind: "gemini", bin: "gemini" }));
    expect(selectAgentCounts(stale, gem, 100)).toEqual({ enabled: 1, connected: 1, available: 1 });
    expect(selectAgentCounts(stale, null, 100)).toEqual({ enabled: 1, connected: 0, available: 0 });
  });

  test("one provider is one row, whatever its profiles", () => {
    const gw = {
      profiles: [
        prof("agy-impl", "agy"),
        prof("gemini-impl", "gemini"),
        prof("gemini-plan", "gemini"),
        prof("claude-impl", "claude", "auth: Not logged in"),
      ],
    };
    const gem = (id: string, over: Partial<AgentConnectProfile> = {}) =>
      entry({ id, kind: "gemini", bin: "gemini", ...over });
    const on = { state: "connected", credentials: "secret", set_keys: ["GEMINI_API_KEY"] } as const;
    const both = report(
      gem("gemini-impl", { ...on, set_keys: ["GEMINI_API_KEY"] }),
      gem("gemini-plan", { ...on, set_keys: ["GEMINI_API_KEY"] }),
    );
    const rows = selectAgentProviders(gw, both, 100);
    expect(rows.map((r) => [r.name, r.connected, r.profiles.length])).toEqual([
      ["Gemini", true, 2],
      ["Claude", false, 1],
    ]);
    expect(rows[0]?.savedKeys).toEqual(["GEMINI_API_KEY"]);
    expect(selectAgentCounts(gw, both, 100)).toEqual({ enabled: 2, connected: 1, available: 1 });
    expect(selectProviderAlerts(gw, 100, both).map((a) => a.kind)).toEqual(["claude"]);

    const half = report(
      gem("gemini-impl", { ...on, set_keys: ["GEMINI_API_KEY"] }),
      gem("gemini-plan", { state: "unconnected", credentials: "none" }),
    );
    expect(selectAgentProviders(gw, half, 100)[0]).toMatchObject({
      connected: false,
      line: { tone: "warn" },
    });

    // A second login directory is a second account.
    const pool = [prof("claude-a", "claude"), { ...prof("claude-b", "claude"), account_dir: "/b" }];
    expect(selectAgentProviders({ profiles: pool }, null, 100).map((r) => r.name)).toEqual([
      "Claude（claude-a）",
      "Claude（claude-b）",
    ]);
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
