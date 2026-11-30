import type {
  AgentProfile,
  LedgerEvent,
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
  "holdout_testing",
  "releasing",
  "researching",
  "waiting_human",
  "intake",
  "live",
  "rejected",
] as const;

export const PIPELINE_STEPS: readonly TicketStage[] = [
  "intake",
  "implementing",
  "verifying",
  "reviewing",
  "holdout_testing",
  "releasing",
  "live",
] as const;

export const STAGE_LABELS: Record<TicketStage, string> = {
  implementing: "Implementing",
  verifying: "Verifying",
  reviewing: "Reviewing",
  holdout_testing: "Holdout Testing",
  releasing: "Releasing",
  researching: "Researching",
  waiting_human: "Waiting Human",
  intake: "Intake",
  live: "Live",
  rejected: "Rejected",
};

export function shortSha(sha: string | undefined | null): string {
  if (!sha) return "—";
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

const ESC_CODE = 0x1b;
const BEL_CODE = 0x07;

/**
 * Strips ANSI escape sequences (CSI colors/cursor codes, OSC sequences, and 2-byte ESC codes)
 * in a single linear pass without control-character regexes.
 */
export function stripAnsi(input: string): string {
  if (!input || !input.includes("\u001b")) return input;
  let out = "";
  let i = 0;
  while (i < input.length) {
    if (input.charCodeAt(i) !== ESC_CODE) {
      out += input[i];
      i += 1;
      continue;
    }
    const next = i + 1 < input.length ? input[i + 1] : "";
    if (next === "[") {
      // CSI sequence: ESC [ <params> <final byte 0x40..0x7E>
      i += 2;
      while (i < input.length) {
        const c = input.charCodeAt(i);
        i += 1;
        if (c >= 0x40 && c <= 0x7e) break;
      }
      continue;
    }
    if (next === "]") {
      // OSC sequence: ESC ] ... (BEL | ESC \)
      i += 2;
      while (i < input.length) {
        const c = input.charCodeAt(i);
        if (c === BEL_CODE) {
          i += 1;
          break;
        }
        if (c === ESC_CODE && i + 1 < input.length && input[i + 1] === "\\") {
          i += 2;
          break;
        }
        i += 1;
      }
      continue;
    }
    if (next) {
      const c = next.charCodeAt(0);
      if (c >= 0x40 && c <= 0x7e) {
        i += 2;
        continue;
      }
    }
    i += 1;
  }
  return out;
}

const RUN_STAGE_PREFIXES: readonly (readonly [string, string])[] = [
  ["impl-", "implementing"],
  ["verify-", "verifying"],
  ["review-", "reviewing"],
  ["holdout-", "holdout"],
  ["release-", "releasing"],
  ["research-", "researching"],
  ["rollback-", "rollback"],
  ["plan-", "planning"],
  ["gw-cli-", "gateway"],
];

export function inferRunStage(runId: string): string {
  const lower = runId.toLowerCase();
  for (const [prefix, stage] of RUN_STAGE_PREFIXES) {
    if (lower.startsWith(prefix)) return stage;
  }
  return "run";
}

export function formatDurationMs(durationMs: number): string {
  if (!Number.isFinite(durationMs) || durationMs < 0) return "0ms";
  if (durationMs < 1000) return `${Math.round(durationMs)}ms`;
  if (durationMs < 60_000) return `${(Math.round(durationMs / 100) / 10).toFixed(1)}s`;
  const mins = Math.floor(durationMs / 60_000);
  const secs = Math.round((durationMs % 60_000) / 1000);
  return `${mins}m ${secs}s`;
}

function isAsciiAlphaNum(code: number): boolean {
  return (
    (code >= 48 && code <= 57) || // 0-9
    (code >= 65 && code <= 90) || // A-Z
    (code >= 97 && code <= 122) // a-z
  );
}

export function matchesTicketId(text: string, ticketId: string): boolean {
  if (!text || !ticketId) return false;
  let from = 0;
  while (from <= text.length - ticketId.length) {
    const idx = text.indexOf(ticketId, from);
    if (idx === -1) return false;
    const leftOk = idx === 0 || !isAsciiAlphaNum(text.charCodeAt(idx - 1));
    const end = idx + ticketId.length;
    const rightOk = end === text.length || !isAsciiAlphaNum(text.charCodeAt(end));
    if (leftOk && rightOk) return true;
    from = idx + 1;
  }
  return false;
}

export function selectTicketRuns(runs: readonly RunRecord[], ticketId: string): RunRecord[] {
  return runs.filter(
    (run) => matchesTicketId(run.run_id, ticketId) || matchesTicketId(run.file_name, ticketId),
  );
}

export function selectTicketEvents(
  events: readonly LedgerEvent[],
  ticketId: string,
): LedgerEvent[] {
  return events.filter((ev) => ev.entity_id === ticketId).sort((a, b) => b.seq - a.seq);
}

function receiptToFallbackRun(receipt: ReceiptSummary): RunRecord {
  const fallbackId = receipt.name.endsWith(".json") ? receipt.name.slice(0, -5) : receipt.name;
  try {
    const parsed = JSON.parse(receipt.tail) as Partial<RunRecord>;
    if (parsed && typeof parsed === "object" && ("run_id" in parsed || "command" in parsed)) {
      return {
        run_id: typeof parsed.run_id === "string" ? parsed.run_id : fallbackId,
        command: typeof parsed.command === "string" ? parsed.command : "",
        exit_code: typeof parsed.exit_code === "number" ? parsed.exit_code : 0,
        duration_ms: typeof parsed.duration_ms === "number" ? parsed.duration_ms : 0,
        stdout: typeof parsed.stdout === "string" ? parsed.stdout : "",
        stderr: typeof parsed.stderr === "string" ? parsed.stderr : "",
        file_name: receipt.name,
        size_bytes: receipt.size_bytes,
      };
    }
  } catch {
    // Non-JSON or truncated receipt tail; fall back to raw stdout text.
  }
  return {
    run_id: fallbackId,
    command: "",
    exit_code: 0,
    duration_ms: 0,
    stdout: receipt.tail,
    stderr: "",
    file_name: receipt.name,
    size_bytes: receipt.size_bytes,
  };
}

export function resolveTelemetryRuns(
  snapshot: Partial<Pick<TelemetrySnapshot, "runs" | "receipts">>,
): RunRecord[] {
  if (Array.isArray(snapshot.runs)) return snapshot.runs;
  if (Array.isArray(snapshot.receipts)) return snapshot.receipts.map(receiptToFallbackRun);
  return [];
}

export function normalizeTelemetrySnapshot(parsed: Partial<TelemetrySnapshot>): TelemetrySnapshot {
  const base = createEmptyTelemetry(parsed.node?.name ?? "local", parsed.node?.timestamp ?? 0);
  const events: LedgerEvent[] = Array.isArray(parsed.events)
    ? parsed.events.map((ev) => ({
        seq: typeof ev.seq === "number" ? ev.seq : 0,
        timestamp: typeof ev.timestamp === "number" ? ev.timestamp : 0,
        kind: typeof ev.kind === "string" ? ev.kind : "",
        actor: typeof ev.actor === "string" ? ev.actor : "",
        project_id: typeof ev.project_id === "string" ? ev.project_id : "",
        entity_id: typeof ev.entity_id === "string" ? ev.entity_id : "",
        message: typeof ev.message === "string" ? ev.message : "",
      }))
    : [];
  const receipts = Array.isArray(parsed.receipts) ? parsed.receipts : [];
  const runs = resolveTelemetryRuns({ runs: parsed.runs, receipts });
  return {
    node: { ...base.node, ...parsed.node },
    ledger: { ...base.ledger, ...parsed.ledger },
    gateway: { ...base.gateway, ...parsed.gateway },
    self_upgrade: { ...base.self_upgrade, ...parsed.self_upgrade },
    events,
    usage: Array.isArray(parsed.usage) ? parsed.usage : [],
    runs,
    receipts,
  };
}

export function parseTelemetrySnapshot(raw: string): TelemetrySnapshot {
  return normalizeTelemetrySnapshot(JSON.parse(raw) as Partial<TelemetrySnapshot>);
}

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
    gateway: { version: 1, default_magpie_endpoint: "", profiles: [], groups: [] },
    self_upgrade: {
      consecutive_failures: 0,
      frozen: false,
      upgrades_succeeded: 0,
      upgrades_rolled_back: 0,
      last_good_sha: "",
    },
    events: [],
    usage: [],
    runs: [],
    receipts: [],
  };
}
