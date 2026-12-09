import type { AgentProfile } from "./types";

/** One profile as `kobo agent status --save` saw it (runtime/agent/connect_io.zig). */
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
  label: "未接入" | "已接入" | "冷却中" | "未知";
  tone: "live" | "warn" | "danger";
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

/** The 智能体 page's connection status for a profile; null before the first saved report. */
export function selectAgentConnection(
  p: Pick<AgentProfile, "id" | "cooldown_until" | "unavailable_reason">,
  report: AgentConnectReport | null | undefined,
  nowSec: number,
): AgentConnection | null {
  const c = report?.profiles.find((x) => x.id === p.id);
  if (!c) return null;
  if (c.state === "unconnected") {
    const reason = c.binary ? "没有凭据：既无 secret 也无登录目录" : `镜像中没有 ${c.bin}`;
    return { label: "未接入", tone: "danger", reason, hint: connectHint(c) };
  }
  const unavailable = liveUnavailableReason(p, c);
  // Kobo cannot read the secret, but the CLI said it is not logged in and the console saved no
  // key for it: that is a missing login, not an unknown.
  const auth = isAuthReason(unavailable);
  if (auth && c.state !== "connected" && (c.set_keys ?? []).length === 0) {
    return {
      label: "未接入",
      tone: "danger",
      reason: `还没登录：${unavailable}`,
      hint: connectHint(c),
    };
  }
  if (unavailable && p.cooldown_until > nowSec) {
    return { label: "冷却中", tone: "warn", reason: unavailable, hint: auth ? connectHint(c) : "" };
  }
  if (c.state === "unknown") {
    return {
      label: "未知",
      tone: "warn",
      reason: "无法确认凭据：Kobo 无权读取 secret，或该 CLI 的登录文件未知",
      hint: connectHint(c),
    };
  }
  const reason =
    c.credentials === "secret"
      ? `凭据来自 secret（${c.secret === "present" ? c.secret_name : report?.shared_secret}）`
      : c.credentials === "home"
        ? `登录目录 ${c.home}`
        : "无需凭据";
  return { label: "已接入", tone: "live", reason, hint: "" };
}
