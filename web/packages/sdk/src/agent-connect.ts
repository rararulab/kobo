import type { AgentProfile } from "./types";

/** One profile as `kobo agent status --save` saw it (runtime/agent_connect_io.zig). */
export interface AgentConnectProfile {
  id: string;
  kind: string;
  bin: string;
  /** The agent CLI is in the image. */
  binary: boolean;
  /** `kobo-agent-<id>`: the profile's optional credential secret. */
  secret_name: string;
  secret: "present" | "absent" | "unknown";
  /** Volume subPath its pods mount as $HOME (`agent-homes/<id>` or the shared `agent-home`). */
  home: string;
  home_login: boolean | null;
  credentials: "secret" | "home" | "none" | "unknown" | "not_needed";
  state: "connected" | "unconnected" | "unknown";
  /** Key names saved from the console (never their values), and when. */
  set_keys?: string[];
  set_at?: number;
}

export interface AgentConnectReport {
  checked_at: number;
  in_cluster: boolean;
  shared_secret: string;
  profiles: AgentConnectProfile[];
}

export interface AgentConnection {
  label: "未接入" | "已接入" | "冷却中";
  reason: string;
  /** One line on how to connect it; empty when nothing is needed. */
  hint: string;
}

const TOKEN_KEY: Record<string, string> = {
  claude: "CLAUDE_CODE_OAUTH_TOKEN",
  codex: "CODEX_API_KEY",
  gemini: "GEMINI_API_KEY",
};

function connectHint(c: AgentConnectProfile): string {
  if (c.kind === "agy") return "agy 不在镜像中（未发布到 npm），k8s 上暂不能接入";
  if (!c.binary) return `镜像中没有 ${c.bin}：升级到包含它的 Kobo 镜像`;
  const key = TOKEN_KEY[c.kind];
  const login = `kobo agent login ${c.id}`;
  return key ? `接入：secret ${c.secret_name}（${key}）或 ${login}` : `接入：${login}`;
}

/** An `unavailable_reason` saying the CLI is not logged in: `auth: …`, a 401, "Not logged in". */
export function isAuthReason(reason: string | undefined): boolean {
  if (!reason) return false;
  return reason.startsWith("auth") || /\b401\b|unauthori[sz]ed|not logged in/i.test(reason);
}

/** `unavailable_reason` minus what the saved report disproves: a missing binary the image has. */
export function liveUnavailableReason(
  p: Pick<AgentProfile, "unavailable_reason">,
  c: Pick<AgentConnectProfile, "binary"> | undefined,
): string {
  const reason = p.unavailable_reason ?? "";
  return c?.binary && reason.startsWith("missing") ? "" : reason;
}

/** agy is not published to npm, so the k8s image cannot carry it. */
export function isAgentUnsupported(p: Pick<AgentProfile, "kind">): boolean {
  return p.kind === "agy";
}

/**
 * Whether a profile can take work: the one rule behind the 智能体 rows, the 总览 counts, the 工单
 * alert and (as `availability` in `src/engine/agent_connect.zig`) the `factory_agents` metric.
 * cooling: it has a login, but cannot run until its cooldown ends or the login is fixed.
 */
export type AgentState = "off" | "unsupported" | "unconnected" | "cooling" | "available";

export interface AgentStatus {
  state: AgentState;
  /** The failure that still stands; empty when there is none. */
  reason: string;
}

type StatusProfile = Pick<
  AgentProfile,
  "id" | "kind" | "bin" | "enabled" | "cooldown_until" | "unavailable_reason" | "last_ok_at"
>;

/** A quota heals by itself when its cooldown ends, and says the login works. */
const isQuotaReason = (reason: string) => reason.startsWith("quota") && !isAuthReason(reason);

/** A run passed since the last key change and the last failure (running out of quota is not one). */
function provenByRun(p: StatusProfile, c: AgentConnectProfile): boolean {
  const reason = p.unavailable_reason ?? "";
  return (p.last_ok_at ?? 0) > (c.set_at ?? 0) && (!reason || isQuotaReason(reason));
}

export function agentState(
  p: StatusProfile,
  profiles: readonly StatusProfile[],
  report: AgentConnectReport | null | undefined,
  nowSec: number,
): AgentStatus {
  if (!p.enabled) return { state: "off", reason: "" };
  if (isAgentUnsupported(p)) return { state: "unsupported", reason: "" };
  const c = report?.profiles.find((x) => x.id === p.id);
  let reason = liveUnavailableReason(p, c);
  if (c) {
    const hasKey = (c.set_keys ?? []).length > 0;
    if (c.state === "unconnected" || (c.state === "unknown" && !hasKey && !provenByRun(p, c))) {
      return { state: "unconnected", reason };
    }
  } else {
    // Without a report, a profile that has not run yet shares what others learned about its CLI.
    const sibling = profiles
      .filter((x) => x.enabled && x.unavailable_reason && x.kind === p.kind && x.bin === p.bin)
      .pop();
    reason ||= sibling?.unavailable_reason ?? "";
    if (isAuthReason(reason) || reason.startsWith("missing")) {
      return { state: "unconnected", reason };
    }
  }
  // A cooldown without a reason (a failed task) does not stop the gateway from using the agent.
  const blocked = reason !== "" && (p.cooldown_until > nowSec || !isQuotaReason(reason));
  return { state: blocked ? "cooling" : "available", reason };
}

/** Why a profile is connected or not, and how to connect it; null before the first saved report. */
export function selectAgentConnection(
  p: Pick<AgentProfile, "id">,
  { state, reason }: AgentStatus,
  report: AgentConnectReport | null | undefined,
): AgentConnection | null {
  const c = report?.profiles.find((x) => x.id === p.id);
  if (!c) return null;
  if (state === "cooling") {
    return { label: "冷却中", reason, hint: isAuthReason(reason) ? connectHint(c) : "" };
  }
  if (c.state === "unconnected" || state === "unconnected") {
    const why = !c.binary
      ? `镜像中没有 ${c.bin}`
      : isAuthReason(reason)
        ? `还没登录：${reason}`
        : c.state === "unconnected"
          ? "没有凭据：既无 secret 也无登录目录"
          : "没有找到登录或密钥，也没有成功运行过";
    return { label: "未接入", reason: why, hint: connectHint(c) };
  }
  const source =
    c.credentials === "secret"
      ? `凭据来自 secret（${c.secret === "present" ? c.secret_name : report?.shared_secret}）`
      : c.credentials === "home"
        ? `登录目录 ${c.home}`
        : c.credentials === "not_needed"
          ? "无需凭据"
          : "最近一次运行成功";
  return { label: "已接入", reason: source, hint: "" };
}
