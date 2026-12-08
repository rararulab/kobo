import { describe, expect, test } from "bun:test";
import {
  type AgentConnectProfile,
  type AgentConnectReport,
  agentState,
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
const prof = {
  id: "claude-impl",
  kind: "claude",
  bin: "claude",
  enabled: true,
  cooldown_until: 0,
  unavailable_reason: "",
};
type Prof = typeof prof & { last_ok_at?: number };
const connection = (p: Prof, r: AgentConnectReport | null, now: number) =>
  selectAgentConnection(p, agentState(p, [p], r, now), r);
const unknown = entry({ secret: "unknown", credentials: "unknown", state: "unknown" });

describe("selectAgentConnection", () => {
  test("no saved report: nothing to show", () => {
    expect(connection(prof, null, 100)).toBeNull();
  });

  test("unconnected says why and how to connect", () => {
    const c = connection(prof, report(entry({})), 100);
    expect(c?.label).toBe("未接入");
    expect(c?.hint).toContain("kobo-agent-claude-impl");
    expect(c?.hint).toContain("CLAUDE_CODE_OAUTH_TOKEN");
    expect(c?.hint).toContain("kobo agent login claude-impl");
    const missing = connection(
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
    expect(connection(prof, report(ok), 100)).toEqual({
      label: "已接入",
      reason: "登录目录 agent-homes/claude-impl",
      hint: "",
    });
    const cooling = { ...prof, cooldown_until: 200, unavailable_reason: "quota: resets in 1h" };
    expect(connection(cooling, report(ok), 100)?.label).toBe("冷却中");
    expect(connection(cooling, report(ok), 300)?.label).toBe("已接入");
  });

  // The same cases as "availability follows the saved report" in src/engine/agent_connect.zig.
  test("an unknown login counts as connected only with proof", () => {
    const state = (p: Partial<Prof>, c = unknown) =>
      agentState({ ...prof, ...p }, [], report(c), 100).state;
    const missing = "missing: agent binary not found";
    expect(state({})).toBe("unconnected");
    expect(state({ unavailable_reason: missing })).toBe("unconnected");
    expect(state({ unavailable_reason: "auth: Not logged in" })).toBe("unconnected");
    expect(state({}, { ...unknown, set_keys: ["CLAUDE_CODE_OAUTH_TOKEN"] })).toBe("available");
    expect(state({}, { ...unknown, state: "connected", credentials: "home" })).toBe("available");
    // A run that passed proves it, until a key change or a newer failure.
    expect(state({ last_ok_at: 50 })).toBe("available");
    expect(state({ last_ok_at: 50 }, { ...unknown, set_at: 60 })).toBe("unconnected");
    expect(state({ last_ok_at: 50, unavailable_reason: missing })).toBe("unconnected");
    expect(state({ last_ok_at: 50, unavailable_reason: "quota: 401 x" })).toBe("unconnected");
    const quota = { last_ok_at: 50, unavailable_reason: "quota: Resets in 2h" };
    expect(state({ ...quota, cooldown_until: 200 })).toBe("cooling");
    expect(state(quota)).toBe("available");
  });

  test("a failed login says so; with a saved key it is connected but cannot run", () => {
    for (const reason of ["auth: Not logged in", "other: 401 Unauthorized"]) {
      const c = connection({ ...prof, unavailable_reason: reason }, report(unknown), 100);
      expect(c?.label).toBe("未接入");
      expect(c?.reason.startsWith("还没登录")).toBe(true);
    }
    const saved = { ...unknown, set_keys: ["CLAUDE_CODE_OAUTH_TOKEN"] };
    const bad = { ...prof, unavailable_reason: "auth: token revoked" };
    expect(agentState(bad, [bad], report(saved), 100).state).toBe("cooling");
    // Another account's failed login does not spoil a profile with its own report.
    expect(agentState(prof, [bad], report(saved), 100).state).toBe("available");
    expect(agentState(prof, [bad], null, 100).state).toBe("unconnected");
    // A failed task cools the profile down, but the gateway still uses it.
    expect(agentState({ ...prof, cooldown_until: 200 }, [], null, 100).state).toBe("available");
    expect(isAuthReason("quota: resets in 1h")).toBe(false);
  });

  test("a missing-binary reason is dropped once the image has the binary", () => {
    const p = { unavailable_reason: "missing: agent binary not found" };
    expect(liveUnavailableReason(p, { binary: true })).toBe("");
    expect(liveUnavailableReason(p, { binary: false })).toBe(p.unavailable_reason);
    expect(liveUnavailableReason(p, undefined)).toBe(p.unavailable_reason);
    const ok = entry({ state: "connected", credentials: "home" });
    expect(agentState({ ...prof, ...p, cooldown_until: 200 }, [], report(ok), 100)).toEqual({
      state: "available",
      reason: "",
    });
  });
});
