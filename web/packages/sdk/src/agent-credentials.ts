import {
  type AgentConnectReport,
  type AgentConnection,
  isAuthReason,
  selectAgentConnection,
} from "./agent-connect";
import { selectAgentAlerts } from "./selectors";
import type { AgentAlert, AgentProfile, GatewaySnapshot } from "./types";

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

/** `POST /api/v1/agents/login`: the agent's own CLI signs in on the server; Kobo relays it. */
export interface AgentLoginInput {
  profile_id: string;
  action: "start" | "status" | "submit" | "cancel";
  /** `submit`: the code the sign-in page showed. */
  code?: string;
}

export interface AgentLoginStatus {
  state: "starting" | "waiting" | "done" | "failed" | "cancelled";
  /** The vendor's sign-in page. */
  url: string;
  /** To enter on that page. */
  code: string;
  /** The page shows a code to `submit`. */
  paste_back: boolean;
  error: string;
}

/** How a provider's one credential is obtained. */
export interface ProviderSetup {
  /** What the input takes, "令牌或 API Key". */
  accepts: string;
  /** Where to create an API key. */
  keyUrl: string;
  /** For subscribers: run this on your own computer and paste what it prints. */
  tokenCommand?: string;
  /** The subscription account that can sign in from the console, "ChatGPT". */
  login?: string;
  /** The secret key a pasted value belongs to. */
  keyFor: (value: string) => string;
}

/** The providers the console can connect, by `AgentProfile.kind`. */
export const PROVIDER_SETUP: Record<string, ProviderSetup> = {
  claude: {
    accepts: "订阅令牌或 API Key",
    keyUrl: "https://console.anthropic.com/settings/keys",
    tokenCommand: "claude setup-token",
    login: "Claude",
    keyFor: (v) => (v.startsWith("sk-ant-api") ? "ANTHROPIC_API_KEY" : "CLAUDE_CODE_OAUTH_TOKEN"),
  },
  codex: {
    accepts: "API Key",
    keyUrl: "https://platform.openai.com/api-keys",
    login: "ChatGPT",
    keyFor: () => "CODEX_API_KEY",
  },
  gemini: {
    accepts: "API Key",
    keyUrl: "https://aistudio.google.com/apikey",
    keyFor: () => "GEMINI_API_KEY",
  },
};

/** Mirrors the server: one line of printable ASCII, no spaces, at most 2048 characters. */
export function credentialValueError(value: string): string | null {
  if (value.length === 0) return "请粘贴密钥";
  if (value.length > 2048) return "太长了：密钥最多 2048 个字符";
  if (!/^[\x21-\x7e]+$/.test(value)) return "密钥里有空格、换行或非 ASCII 字符";
  return null;
}

const POD_EXEC = "kubectl -n kobo exec -it deploy/kobo-worker --";
const STATE_DIR = "/work/repo/.factory";

/** Adopts a GitHub repo as a project; on k8s from Kobo's checkout, where its templates are. */
export function projectAdoptCommand(inCluster: boolean): string {
  const adopt = "project adopt owner/repo";
  if (!inCluster) return `kobo ${adopt}`;
  return `${POD_EXEC} sh -c 'cd /work/repo && kobo --state-dir ${STATE_DIR} ${adopt}'`;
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
  NoLogin: "这次登录已经中断，请重新登录",
  LoginMissing: "登录完成了，但没有找到登录文件，请重新登录",
  LoginUnsupported: "这个智能体不能用账号登录",
  // A backend from before the login route.
  "not found": "后端还没更新到支持账号登录的版本，先用下面的密钥",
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
  if (isAgentUnsupported(p)) return { tone: "off", text: "暂不支持 · k8s 镜像里没有 agy" };
  const noLogin = "未接入 · 还没登录，点「接入」";
  if (conn?.label === "未接入") {
    return {
      tone: "danger",
      text: conn.reason.startsWith("还没登录") ? noLogin : "未接入 · 点「接入」",
    };
  }
  if (p.cooldown_until > nowSec) {
    return { tone: "warn", text: `冷却中 · ${formatRecoverIn(p.cooldown_until - nowSec)}` };
  }
  // Without a saved report the last run's auth failure is still the best signal there is.
  if (!conn && isAuthReason(p.unavailable_reason)) return { tone: "danger", text: noLogin };
  if (conn?.label === "未知") return { tone: "warn", text: "还没接入 · 点「接入」" };
  if (conn?.label === "已接入") return { tone: "live", text: "已接入 · 可用" };
  return { tone: "live", text: "就绪 · 可用" };
}

/** agy is not published to npm, so the k8s image cannot carry it. */
export function isAgentUnsupported(p: Pick<AgentProfile, "kind">): boolean {
  return p.kind === "agy";
}

const BRAND_NAME: Record<string, string> = {
  claude: "Claude",
  codex: "Codex",
  gemini: "Gemini",
  agy: "Antigravity",
  shell: "Shell",
};

/** "Claude" from kind `claude`. */
export function providerName(kind: string): string {
  return BRAND_NAME[kind] ?? kind.charAt(0).toUpperCase() + kind.slice(1);
}

/**
 * One account at one provider. Kobo keeps a profile per role (`gemini-impl`, `gemini-plan`), but
 * they share the login, so people see and connect them as one.
 */
export interface AgentProvider {
  key: string;
  kind: string;
  name: string;
  profiles: AgentProfile[];
  /** At least one profile takes part in routing. */
  enabled: boolean;
  connected: boolean;
  line: AgentStatusLine;
  /** Names of the keys saved from the console. */
  savedKeys: string[];
}

/** The gateway's own rule for "same account" (`gateway.zig`, shared health). */
function accountKey(p: AgentProfile): string {
  return [p.kind, p.account_dir ?? "", p.bin].join("|");
}

const TONE_RANK = { live: 0, warn: 1, danger: 2, off: 3 } as const;

/** The 智能体 rows, usable first. agy is left out: it cannot be connected. */
export function selectAgentProviders(
  gw: Pick<GatewaySnapshot, "profiles">,
  report: AgentConnectReport | null | undefined,
  nowSec: number,
): AgentProvider[] {
  const accounts = new Map<string, AgentProfile[]>();
  for (const p of gw.profiles) {
    if (isAgentUnsupported(p)) continue;
    accounts.set(accountKey(p), [...(accounts.get(accountKey(p)) ?? []), p]);
  }
  const kinds = [...accounts.values()].map((ps) => ps[0]?.kind);
  const out: AgentProvider[] = [];
  for (const [key, profiles] of accounts) {
    const first = profiles[0];
    if (!first) continue;
    const states = profiles
      .map((p) => {
        const conn = selectAgentConnection(p, report, nowSec);
        return { conn, line: agentStatusLine(p, conn, nowSec) };
      })
      .sort((a, b) => TONE_RANK[a.line.tone] - TONE_RANK[b.line.tone]);
    const best = states[0];
    if (!best) continue;
    const partly = best.line.tone === "live" && states.some((s) => s.line.tone === "danger");
    const saved = profiles.flatMap(
      (p) => report?.profiles.find((c) => c.id === p.id)?.set_keys ?? [],
    );
    const severalAccounts = kinds.filter((k) => k === first.kind).length > 1;
    out.push({
      key,
      kind: first.kind,
      name: severalAccounts
        ? `${providerName(first.kind)}（${first.id}）`
        : providerName(first.kind),
      profiles,
      enabled: profiles.some((p) => p.enabled),
      connected: !partly && (best.conn?.label === "已接入" || best.conn?.label === "冷却中"),
      line: partly ? { tone: "warn", text: "只接入了一部分 · 重新保存一次密钥" } : best.line,
      savedKeys: [...new Set(saved)],
    });
  }
  return out.sort((a, b) => TONE_RANK[a.line.tone] - TONE_RANK[b.line.tone]);
}

/** One alert per provider account, and only when none of its profiles can work. */
export function selectProviderAlerts(
  gw: Pick<GatewaySnapshot, "profiles">,
  nowSec: number,
  report?: AgentConnectReport | null,
): AgentAlert[] {
  const alerts = new Map(selectAgentAlerts(gw, nowSec, report).map((a) => [a.profile_id, a]));
  return selectAgentProviders(gw, report, nowSec).flatMap((provider) => {
    const on = provider.profiles.filter((p) => p.enabled);
    const first = alerts.get(on[0]?.id ?? "");
    return first && on.every((p) => alerts.has(p.id)) ? [first] : [];
  });
}

export interface AgentCounts {
  /** Providers that are turned on. */
  enabled: number;
  /** Those with a credential, or no sign that they lack one. */
  connected: number;
  /** Connected ones that can take work right now. */
  available: number;
}

/** What the 总览 live strip counts: providers, by the same rules as the 智能体 rows. */
export function selectAgentCounts(
  gw: Pick<GatewaySnapshot, "profiles">,
  report: AgentConnectReport | null | undefined,
  nowSec: number,
): AgentCounts {
  const alerts = new Map(selectAgentAlerts(gw, nowSec, report).map((a) => [a.profile_id, a]));
  const out: AgentCounts = { enabled: 0, connected: 0, available: 0 };
  for (const provider of selectAgentProviders(gw, report, nowSec)) {
    if (!provider.enabled) continue;
    out.enabled += 1;
    const connected = provider.profiles.filter((p) => {
      const category = alerts.get(p.id)?.category;
      const label = selectAgentConnection(p, report, nowSec)?.label;
      return p.enabled && label !== "未接入" && category !== "auth" && category !== "missing";
    });
    if (connected.length > 0) out.connected += 1;
    if (connected.some((p) => !alerts.has(p.id))) out.available += 1;
  }
  return out;
}
