import { type AgentConnectReport, liveUnavailableReason } from "./agent-connect";
import type {
  ActiveRunRecord,
  AgentAlert,
  AgentProfile,
  GatewaySnapshot,
  LedgerEvent,
  ParsedRunRecord,
  ReceiptSummary,
  RunRecord,
  TelemetrySnapshot,
  Ticket,
  TicketStage,
} from "./types";

export const STAGE_ORDER: readonly TicketStage[] = [
  "implementing",
  "verifying",
  "reviewing",
  "holdout",
  "releasing",
  "researching",
  "waiting_human",
  "queued",
  "live",
  "failed",
  "cancelled",
] as const;

export const PIPELINE_STEPS: readonly TicketStage[] = [
  "queued",
  "implementing",
  "verifying",
  "reviewing",
  "holdout",
  "releasing",
  "live",
] as const;

export const STAGE_LABELS: Record<TicketStage, string> = {
  implementing: "开发中",
  verifying: "验证中",
  reviewing: "评审中",
  holdout: "留出测试",
  releasing: "发布中",
  researching: "调研中",
  waiting_human: "等你处理",
  queued: "排队中",
  live: "已上线",
  cancelled: "已取消",
  failed: "失败",
};

export function shortSha(sha: string | undefined | null): string {
  if (!sha) return "无";
  return sha.length > 10 ? sha.slice(0, 7) : sha;
}

export function isShaPinned(
  ticket: Pick<Ticket, "candidate_sha" | "verified_sha" | "reviewed_sha">,
): boolean {
  return Boolean(
    ticket.candidate_sha &&
      ticket.verified_sha === ticket.candidate_sha &&
      ticket.reviewed_sha === ticket.candidate_sha,
  );
}

export function filterTickets(
  tickets: readonly Ticket[],
  projectId: string,
  query: string,
): Ticket[] {
  const q = query.trim().toLowerCase();
  return tickets.filter((t) => {
    if (projectId && t.project_id !== projectId) return false;
    if (!q) return true;
    return (
      t.id.toLowerCase().includes(q) ||
      t.title.toLowerCase().includes(q) ||
      t.stage.toLowerCase().includes(q) ||
      t.kind.toLowerCase().includes(q)
    );
  });
}

export interface StageGroup {
  stage: TicketStage;
  label: string;
  tickets: Ticket[];
}

export function groupTicketsByStage(tickets: readonly Ticket[]): StageGroup[] {
  const groups: StageGroup[] = [];
  for (const stage of STAGE_ORDER) {
    const items = tickets.filter((t) => t.stage === stage);
    if (items.length > 0) {
      groups.push({ stage, label: STAGE_LABELS[stage], tickets: items });
    }
  }
  return groups;
}

export function isProfileCoolingDown(
  profile: Pick<AgentProfile, "cooldown_until">,
  nowUnixSec: number,
): boolean {
  return profile.cooldown_until > nowUnixSec;
}

export type BoardColumnId = "backlog" | "in_progress" | "verifying" | "waiting" | "shipped";

export interface BoardColumnSpec {
  id: BoardColumnId;
  label: string;
  stages: readonly TicketStage[];
}

export const BOARD_COLUMNS: readonly BoardColumnSpec[] = [
  { id: "backlog", label: "待开始", stages: ["queued", "researching"] },
  { id: "in_progress", label: "进行中", stages: ["implementing"] },
  {
    id: "verifying",
    label: "评审与验证",
    stages: ["verifying", "reviewing", "holdout", "releasing"],
  },
  { id: "waiting", label: "阻塞 / 待人工", stages: ["waiting_human", "failed"] },
  { id: "shipped", label: "已上线", stages: ["live"] },
] as const;

export function getEventMessage(ev: Pick<LedgerEvent, "message" | "payload">): string {
  return ev.message || ev.payload || "";
}

// biome-ignore lint/suspicious/noControlCharactersInRegex: intentional ANSI CSI & OSC stripping
const ANSI_OSC_PATTERN = /\u001b\][^\u0007\u001b]*(?:\u0007|\u001b\\)/g;
// biome-ignore lint/suspicious/noControlCharactersInRegex: intentional ANSI CSI sequence stripping
const ANSI_CSI_PATTERN = /\u001b\[[0-9;?]*[ -/]*[@-~]/g;

export function stripAnsi(input: string): string {
  return input.replace(ANSI_OSC_PATTERN, "").replace(ANSI_CSI_PATTERN, "");
}

export function inferRunStage(runId: string): string {
  const lower = runId.toLowerCase();
  if (lower.startsWith("impl-")) return "implementing";
  if (lower.startsWith("verify-")) return "verifying";
  if (lower.startsWith("review-")) return "reviewing";
  if (lower.startsWith("holdout-")) return "holdout";
  if (lower.startsWith("release-")) return "releasing";
  if (lower.startsWith("research-")) return "researching";
  return "run";
}

function inferMetaFromRunId(runId: string): { stage: string; ticket_id: string } {
  const clean = runId.replace(/\.json$/i, "");
  const ticketMatch = clean.match(/(?:^|[^A-Za-z0-9])([A-Z0-9]+-T\d+)(?:$|[^0-9])/);
  const ticket_id = ticketMatch ? (ticketMatch[1] ?? "") : "";
  return { stage: inferRunStage(clean), ticket_id };
}

export function matchesTicketId(text: string, ticketId: string): boolean {
  if (!ticketId || !text) return false;
  let idx = text.indexOf(ticketId);
  while (idx !== -1) {
    const before = idx > 0 ? text[idx - 1] : "";
    const after = idx + ticketId.length < text.length ? text[idx + ticketId.length] : "";
    const beforeOk = !before || !/[A-Za-z0-9]/.test(before);
    const afterOk = !after || !/[0-9]/.test(after);
    if (beforeOk && afterOk) return true;
    idx = text.indexOf(ticketId, idx + 1);
  }
  return false;
}

export function selectTicketRuns<T extends Pick<RunRecord, "run_id" | "file_name">>(
  runs: readonly T[],
  ticketId: string,
): T[] {
  return runs.filter(
    (r) => matchesTicketId(r.run_id, ticketId) || matchesTicketId(r.file_name, ticketId),
  );
}

export function selectTicketActiveRuns(
  activeRuns: readonly ActiveRunRecord[],
  ticketId: string,
): ActiveRunRecord[] {
  return activeRuns.filter(
    (r) => matchesTicketId(r.run_id, ticketId) || matchesTicketId(r.command, ticketId),
  );
}

export function selectTicketEvents(
  events: readonly LedgerEvent[],
  ticketId: string,
): LedgerEvent[] {
  return events
    .filter((ev) => ev.entity_id === ticketId)
    .slice()
    .sort((a, b) => b.seq - a.seq);
}

export function parseReceiptRun(rec: ReceiptSummary): ParsedRunRecord {
  const fallbackMeta = inferMetaFromRunId(rec.name);
  const raw = rec.tail.trim();
  if (raw.startsWith("{")) {
    try {
      const obj = JSON.parse(raw) as Record<string, unknown>;
      const runId = typeof obj.run_id === "string" ? obj.run_id : rec.name;
      const meta = inferMetaFromRunId(runId);
      return {
        run_id: runId,
        file_name: rec.name,
        size_bytes: rec.size_bytes,
        command: typeof obj.command === "string" ? obj.command : "",
        exit_code: typeof obj.exit_code === "number" ? obj.exit_code : null,
        duration_ms: typeof obj.duration_ms === "number" ? obj.duration_ms : null,
        stdout: stripAnsi(typeof obj.stdout === "string" ? obj.stdout : ""),
        stderr: stripAnsi(typeof obj.stderr === "string" ? obj.stderr : ""),
        stage: meta.stage || fallbackMeta.stage,
        ticket_id: meta.ticket_id || fallbackMeta.ticket_id,
      };
    } catch {
      // Truncated JSON tail — extract fields heuristically so UI remains readable.
      const extractJsonStr = (field: string): string => {
        const needle = `"${field}":"`;
        const idx = raw.indexOf(needle);
        if (idx === -1) return "";
        const start = idx + needle.length;
        let out = "";
        for (let i = start; i < raw.length; i++) {
          const ch = raw[i];
          if (ch === "\\" && i + 1 < raw.length) {
            const next = raw[i + 1];
            if (next === "n") out += "\n";
            else if (next === "t") out += "\t";
            else if (next === "r") out += "\r";
            else if (next === '"' || next === "\\") out += next;
            else out += next;
            i++;
          } else if (ch === '"') {
            break;
          } else {
            out += ch;
          }
        }
        return stripAnsi(out);
      };
      const exitMatch = raw.match(/"exit_code":\s*(-?\d+)/);
      const durMatch = raw.match(/"duration_ms":\s*(\d+)/);
      const stdout = extractJsonStr("stdout");
      const stderr = extractJsonStr("stderr");
      return {
        run_id: rec.name.replace(/\.json$/i, ""),
        file_name: rec.name,
        size_bytes: rec.size_bytes,
        command: extractJsonStr("command"),
        exit_code: exitMatch ? Number(exitMatch[1]) : null,
        duration_ms: durMatch ? Number(durMatch[1]) : null,
        stdout: stdout || stripAnsi(raw),
        stderr,
        stage: fallbackMeta.stage,
        ticket_id: fallbackMeta.ticket_id,
      };
    }
  }
  return {
    run_id: rec.name.replace(/\.json$/i, ""),
    file_name: rec.name,
    size_bytes: rec.size_bytes,
    command: "",
    exit_code: null,
    duration_ms: null,
    stdout: stripAnsi(rec.tail),
    stderr: "",
    stage: fallbackMeta.stage,
    ticket_id: fallbackMeta.ticket_id,
  };
}

export function extractRuns(
  snap: Pick<TelemetrySnapshot, "receipts" | "runs"> | null | undefined,
): ParsedRunRecord[] {
  if (!snap) return [];
  if (snap.runs && snap.runs.length > 0) {
    return snap.runs.map((r) => {
      const meta = inferMetaFromRunId(r.run_id || r.file_name);
      return {
        run_id: r.run_id,
        started_at: r.started_at,
        file_name: r.file_name,
        size_bytes: r.size_bytes,
        command: r.command ?? "",
        exit_code: typeof r.exit_code === "number" ? r.exit_code : null,
        duration_ms: typeof r.duration_ms === "number" ? r.duration_ms : null,
        stdout: stripAnsi(r.stdout ?? ""),
        stderr: stripAnsi(r.stderr ?? ""),
        stage: meta.stage,
        ticket_id: meta.ticket_id,
      };
    });
  }
  return snap.receipts.map(parseReceiptRun);
}

export function resolveTelemetryRuns(
  snap: Pick<Partial<TelemetrySnapshot>, "runs" | "receipts"> | null | undefined,
): RunRecord[] {
  if (!snap) return [];
  if (Array.isArray(snap.runs) && snap.runs.length > 0) {
    return snap.runs;
  }
  const receipts = Array.isArray(snap.receipts) ? snap.receipts : [];
  return receipts.map((rec) => {
    const parsed = parseReceiptRun(rec);
    const hasJson = rec.tail.trim().startsWith("{");
    return {
      run_id: hasJson ? parsed.run_id : rec.name,
      command: parsed.command,
      exit_code: parsed.exit_code ?? 0,
      duration_ms: parsed.duration_ms ?? 0,
      stdout: parsed.stdout,
      stderr: parsed.stderr,
      file_name: rec.name,
      size_bytes: rec.size_bytes,
    };
  });
}

export function normalizeTelemetrySnapshot(
  raw: Partial<TelemetrySnapshot> | null | undefined,
): TelemetrySnapshot {
  const base = createEmptyTelemetry(raw?.node?.name ?? "local", raw?.node?.timestamp ?? 0);
  const events = Array.isArray(raw?.events)
    ? raw.events.map((ev) => ({
        ...ev,
        message: ev.message ?? ev.payload ?? "",
      }))
    : [];
  const receipts = Array.isArray(raw?.receipts) ? raw.receipts : [];
  const runs = resolveTelemetryRuns({ runs: raw?.runs, receipts });
  const active_runs = Array.isArray(raw?.active_runs)
    ? raw.active_runs.map((a) => ({
        ...a,
        stdout_tail: stripAnsi(a.stdout_tail ?? ""),
        stderr_tail: stripAnsi(a.stderr_tail ?? ""),
      }))
    : [];
  return {
    node: { ...base.node, ...(raw?.node ?? {}) },
    ledger: { ...base.ledger, ...(raw?.ledger ?? {}) },
    gateway: { ...base.gateway, ...(raw?.gateway ?? {}) },
    agent_connect: raw?.agent_connect ?? null,
    self_upgrade: { ...base.self_upgrade, ...(raw?.self_upgrade ?? {}) },
    events,
    usage: Array.isArray(raw?.usage) ? raw.usage : [],
    active_runs,
    runs,
    receipts,
    ...(raw?.source ? { source: raw.source } : {}),
    leases: Array.isArray(raw?.leases) ? raw.leases : [],
    intake_jobs: Array.isArray(raw?.intake_jobs) ? raw.intake_jobs : [],
    ...(Array.isArray(raw?.requirements) ? { requirements: raw.requirements } : {}),
  };
}

export function parseTelemetrySnapshot(json: string): TelemetrySnapshot {
  return normalizeTelemetrySnapshot(JSON.parse(json) as Partial<TelemetrySnapshot>);
}

/** Cents as dollars: 14810 -> "$148.10", 500 -> "$5", 0 -> "$0". */
export function formatUsd(cents: number): string {
  const d = cents / 100;
  return `$${Number.isInteger(d) ? d : d.toFixed(2)}`;
}

export function formatDuration(ms: number | null | undefined): string {
  if (ms === null || ms === undefined) return "无";
  if (ms < 1000) return `${ms}ms`;
  if (ms < 60_000) return `${(Math.round(ms / 100) / 10).toFixed(1)}s`;
  const mins = Math.floor(ms / 60_000);
  const rem = Math.round((ms % 60_000) / 1000);
  return `${mins}m ${rem}s`;
}

export const formatDurationMs = formatDuration;

export function createEmptyTelemetry(nodeName: string, nowUnixSec: number): TelemetrySnapshot {
  return {
    node: { name: nodeName, timestamp: nowUnixSec, state_dir: ".factory" },
    ledger: {
      version: 1,
      projects: [],
      tickets: [],
      gates: [],
      incidents: [],
      research: [],
      knowledge: [],
      releases: [],
    },
    gateway: { version: 1, profiles: [], groups: [] },
    self_upgrade: {
      consecutive_failures: 0,
      frozen: false,
      upgrades_succeeded: 0,
      upgrades_rolled_back: 0,
      last_good_sha: "",
    },
    events: [],
    usage: [],
    active_runs: [],
    runs: [],
    receipts: [],
    leases: [],
    intake_jobs: [],
  };
}

const LOGIN_FIX: Record<string, string> = {
  claude: "以节点用户身份运行 `claude` 后执行 `/login`（或 `claude setup-token`）",
  codex: "以节点用户身份运行 `codex login`",
  gemini: "以节点用户身份运行 `gemini` 并登录",
  agy: "以节点用户身份登录 agy",
};

/** Short badge text for an agent alert. */
export const AGENT_ALERT_LABEL: Record<AgentAlert["category"], string> = {
  auth: "需要登录",
  quota: "额度用完",
  missing: "未安装",
  misconfigured: "CLI 参数不兼容",
  other: "不可用",
};

/** Agents the gateway cannot use until something changes: the console's health banner. */
export function selectAgentAlerts(
  gw: Pick<GatewaySnapshot, "profiles">,
  nowSec: number,
  connect?: AgentConnectReport | null,
): AgentAlert[] {
  const out: AgentAlert[] = [];
  const saved = (p: AgentProfile) => connect?.profiles.find((c) => c.id === p.id);
  // Login, install, and quota belong to the CLI on the node, so a profile that has not run yet
  // shares the health of another profile using the same binary.
  const byCli = new Map<string, string>();
  for (const p of gw.profiles) {
    if (p.enabled && p.unavailable_reason) byCli.set(`${p.kind}|${p.bin}`, p.unavailable_reason);
  }
  for (const p of gw.profiles) {
    // A "missing" reason is stale once the saved report says the image has the binary.
    const reason = liveUnavailableReason(
      { unavailable_reason: p.unavailable_reason || byCli.get(`${p.kind}|${p.bin}`) },
      saved(p),
    );
    if (!p.enabled || !reason) continue;
    const sep = reason.indexOf(":");
    const head = sep > 0 ? reason.slice(0, sep) : "";
    const category: AgentAlert["category"] =
      head === "auth" || head === "quota" || head === "missing" || head === "misconfigured"
        ? head
        : "other";
    const fix =
      category === "auth"
        ? (LOGIN_FIX[p.kind] ?? "以节点用户身份重新登录该智能体 CLI")
        : category === "missing"
          ? `在节点的 PATH 中安装 \`${p.bin || p.kind}\``
          : category === "misconfigured"
            ? `节点上安装的 ${p.kind} CLI 不接受 Kobo 的参数：请更新 src/runtime/agent/cli.zig 或固定 CLI 版本`
            : "";
    out.push({
      profile_id: p.id,
      kind: p.kind,
      category,
      detail: stripAnsi(sep > 0 ? reason.slice(sep + 1).trim() : reason).slice(0, 200),
      fix,
      retry_at: p.cooldown_until > nowSec ? p.cooldown_until : 0,
    });
  }
  return out;
}
