import type { AgentConnectReport, AgentConnection } from "./agent-connect";
import type { AgentProfile } from "./types";

/** `POST /api/v1/agents/credentials`: write-only, the value is never returned. */
export interface SetAgentCredentialInput {
  profile_id: string;
  key: string;
  value: string;
}

export interface ClearAgentCredentialInput {
  profile_id: string;
  key: string;
}

export interface AgentCredentialResponse {
  ok: boolean;
  action: "set" | "clear";
  profile_id: string;
  key: string;
  /** The k8s secret written: `kobo-agent-<id>`. */
  secret: string;
}

export interface SetAgentEnabledInput {
  profile_id: string;
  enabled: boolean;
}

/** One tile of the 接入智能体 grid. */
export interface AgentTile {
  id: string;
  section: "subscription" | "api_key";
  /** The agent CLI it connects (`AgentProfile.kind`). */
  kind: string;
  name: string;
  sub: string;
  /** Secret key the tile's paste form writes; absent for login-only tiles. */
  key?: string;
  /** Where to get the key or token. */
  link?: { href: string; label: string };
  /** How to get the value, one plain sentence. */
  steps?: string;
}

export const AGENT_TILES: AgentTile[] = [
  {
    id: "claude-sub",
    section: "subscription",
    kind: "claude",
    name: "Claude 订阅",
    sub: "Pro · Max · Team",
    key: "CLAUDE_CODE_OAUTH_TOKEN",
    steps: "在你自己的电脑上运行 claude setup-token，按提示登录，把打印出的令牌粘贴到这里。",
  },
  {
    id: "chatgpt-sub",
    section: "subscription",
    kind: "codex",
    name: "ChatGPT 订阅",
    sub: "Plus · Pro · Business",
  },
  {
    id: "gemini-sub",
    section: "subscription",
    kind: "gemini",
    name: "Gemini 订阅",
    sub: "Google AI Pro · Ultra · 免费",
  },
  {
    id: "anthropic",
    section: "api_key",
    kind: "claude",
    name: "Anthropic",
    sub: "Claude Code · API Key",
    key: "ANTHROPIC_API_KEY",
    link: { href: "https://console.anthropic.com/settings/keys", label: "console.anthropic.com" },
  },
  {
    id: "openai",
    section: "api_key",
    kind: "codex",
    name: "OpenAI",
    sub: "Codex · API Key",
    key: "CODEX_API_KEY",
    link: { href: "https://platform.openai.com/api-keys", label: "platform.openai.com" },
  },
  {
    id: "gemini",
    section: "api_key",
    kind: "gemini",
    name: "Google Gemini",
    sub: "Gemini CLI · API Key",
    key: "GEMINI_API_KEY",
    link: { href: "https://aistudio.google.com/apikey", label: "aistudio.google.com" },
  },
];

export const AGENT_TILE_SECTIONS: { id: AgentTile["section"]; label: string }[] = [
  { id: "subscription", label: "订阅登录 · 用你已有的订阅" },
  { id: "api_key", label: "API Key · 粘贴密钥即可" },
];

/** Tiles whose name, sub line or kind contains `query` (case-insensitive). */
export function filterAgentTiles(tiles: AgentTile[], query: string): AgentTile[] {
  const q = query.trim().toLowerCase();
  if (!q) return tiles;
  return tiles.filter((t) => `${t.name} ${t.sub} ${t.kind}`.toLowerCase().includes(q));
}

/**
 * A tile is configured when a profile of its kind already uses it: its key was saved from the
 * console, or (login-only tiles) the profile has a login on its home volume.
 */
export function isTileConfigured(
  tile: AgentTile,
  report: AgentConnectReport | null | undefined,
): boolean {
  return (report?.profiles ?? []).some(
    (c) =>
      c.kind === tile.kind &&
      (tile.key ? (c.set_keys ?? []).includes(tile.key) : c.credentials === "home"),
  );
}

/** Mirrors the server: one line of printable ASCII, no spaces, at most 2048 characters. */
export function credentialValueError(value: string): string | null {
  if (value.length === 0) return "请粘贴密钥";
  if (value.length > 2048) return "太长了：密钥最多 2048 个字符";
  if (!/^[\x21-\x7e]+$/.test(value)) return "密钥里有空格、换行或非 ASCII 字符";
  return null;
}

/** The one command that opens a login shell for a subscription account. */
export function agentLoginCommand(profileId: string): string {
  return `kubectl -n kobo exec -it deploy/kobo-worker -- kobo --state-dir /work/repo/.factory agent login ${profileId}`;
}

const API_ERRORS: Record<string, string> = {
  NotInCluster: "只能在 k8s 部署里保存：本地运行的 Kobo 没有可写入的 secret",
  Forbidden: "Kobo 没有写入这个 secret 的权限：在 kobo-gitops 的 Role 里加上它的名字",
  KubectlFailed: "写入失败：kubectl 出错了，稍后再试",
  UnknownKey: "这个智能体不读取该密钥",
  InvalidValue: "密钥里有空格、换行或非 ASCII 字符",
  EmptyValue: "请粘贴密钥",
  ValueTooLong: "太长了：密钥最多 2048 个字符",
  UnknownProfile: "没有这个智能体",
};

/** A credential API error name in plain Chinese. */
export function credentialErrorText(err: unknown): string {
  const name = err instanceof Error ? err.message : String(err);
  return API_ERRORS[name] ?? `保存失败：${name}`;
}

/** "3 小时后恢复" / "5 分钟后恢复" / "20 秒后恢复". */
export function formatRecoverIn(seconds: number): string {
  if (seconds >= 3600) return `${Math.ceil(seconds / 3600)} 小时后恢复`;
  if (seconds >= 60) return `${Math.ceil(seconds / 60)} 分钟后恢复`;
  return `${Math.max(1, Math.ceil(seconds))} 秒后恢复`;
}

export interface AgentStatusLine {
  tone: "live" | "warn" | "danger" | "off";
  /** "已接入 · 可用" — the status word, then one plain fact. */
  text: string;
}

/** The 智能体 row's status line. `conn` is `selectAgentConnection` (null before a report). */
export function agentStatusLine(
  p: Pick<AgentProfile, "kind" | "enabled" | "cooldown_until" | "unavailable_reason">,
  conn: AgentConnection | null,
  nowSec: number,
): AgentStatusLine {
  if (!p.enabled) return { tone: "off", text: "已停用 · 不参与路由" };
  if (p.kind === "agy") return { tone: "off", text: "暂不支持 · k8s 镜像里没有 agy" };
  if (conn?.label === "未接入") return { tone: "danger", text: "未接入 · 点「接入」" };
  if (p.cooldown_until > nowSec) {
    return { tone: "warn", text: `冷却中 · ${formatRecoverIn(p.cooldown_until - nowSec)}` };
  }
  if (conn?.label === "未知") return { tone: "warn", text: "未知 · 无法确认凭据，可点「接入」" };
  if (conn?.label === "已接入") return { tone: "live", text: "已接入 · 可用" };
  return { tone: "live", text: "就绪 · 可用" };
}
