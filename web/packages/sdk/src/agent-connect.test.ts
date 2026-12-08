import { describe, expect, test } from "bun:test";
import {
  type AgentConnectProfile,
  type AgentConnectReport,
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
});
