import { describe, expect, test } from "bun:test";
import {
  type AgentConnectProfile,
  type AgentConnectReport,
  isAuthReason,
  liveUnavailableReason,
  selectAgentConnection,
} from "./agent-connect";

const entry = (over: Partial<AgentConnectProfile>): AgentConnectProfile => ({
  id: "claude-impl",
  kind: "claude",
  bin: "claude",
  binary: true,
  secret_name: "kobo-agent-claude-impl",
  secret: "absent",
  home: "agent-home",
  home_login: false,
  credentials: "none",
  state: "unconnected",
  ...over,
});
const report = (p: AgentConnectProfile): AgentConnectReport => ({
  checked_at: 100,
  in_cluster: true,
  shared_secret: "kobo-agent-env",
  profiles: [p],
});
const prof = { id: "claude-impl", cooldown_until: 0, unavailable_reason: "" };

describe("selectAgentConnection", () => {
  test("no saved report: nothing to show", () => {
    expect(selectAgentConnection(prof, null, 100)).toBeNull();
  });

  test("unconnected says why and how to connect", () => {
    const c = selectAgentConnection(prof, report(entry({})), 100);
    expect(c?.label).toBe("未接入");
    expect(c?.hint).toContain("kobo-agent-claude-impl");
    expect(c?.hint).toContain("CLAUDE_CODE_OAUTH_TOKEN");
    expect(c?.hint).toContain("kobo agent login claude-impl");
    const missing = selectAgentConnection(
      prof,
      report(entry({ kind: "gemini", bin: "gemini", binary: false })),
      100,
    );
    expect(missing?.reason).toBe("镜像中没有 gemini");
  });

  test("connected names the credential source; a live cooldown wins", () => {
    const ok = entry({
      credentials: "home",
      home_login: true,
      home: "agent-homes/claude-impl",
      state: "connected",
    });
    expect(selectAgentConnection(prof, report(ok), 100)).toEqual({
      label: "已接入",
      tone: "live",
      reason: "登录目录 agent-homes/claude-impl",
      hint: "",
    });
    const cooling = { ...prof, cooldown_until: 200, unavailable_reason: "quota: resets in 1h" };
    expect(selectAgentConnection(cooling, report(ok), 100)?.label).toBe("冷却中");
    expect(selectAgentConnection(cooling, report(ok), 300)?.label).toBe("已接入");
  });

  test("unknown when kobo cannot read secrets", () => {
    const c = selectAgentConnection(
      prof,
      report(entry({ secret: "unknown", credentials: "unknown", state: "unknown" })),
      100,
    );
    expect(c?.label).toBe("未知");
  });

  test("an auth failure with no saved key is a missing login, not an unknown", () => {
    const unknown = entry({ secret: "unknown", credentials: "unknown", state: "unknown" });
    for (const reason of ["auth: Not logged in", "other: 401 Unauthorized"]) {
      const c = selectAgentConnection(
        { ...prof, unavailable_reason: reason },
        report(unknown),
        100,
      );
      expect(c?.label).toBe("未接入");
      expect(c?.reason.startsWith("还没登录")).toBe(true);
    }
    // A key saved from the console since: Kobo cannot tell yet, so it stays unknown.
    const saved = { ...unknown, set_keys: ["CLAUDE_CODE_OAUTH_TOKEN"] };
    const after = { ...prof, unavailable_reason: "auth: Not logged in" };
    expect(selectAgentConnection(after, report(saved), 100)?.label).toBe("未知");
    expect(isAuthReason("quota: resets in 1h")).toBe(false);
  });

  test("a missing-binary reason is dropped once the image has the binary", () => {
    const p = { unavailable_reason: "missing: agent binary not found" };
    expect(liveUnavailableReason(p, { binary: true })).toBe("");
    expect(liveUnavailableReason(p, { binary: false })).toBe(p.unavailable_reason);
    expect(liveUnavailableReason(p, undefined)).toBe(p.unavailable_reason);
    const cooling = { ...prof, ...p, cooldown_until: 200 };
    const c = selectAgentConnection(cooling, report(entry({ state: "unknown" })), 100);
    expect(c?.label).toBe("未知");
  });
});
