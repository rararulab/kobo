import type {
  AgentProfile,
  LedgerEvent,
  ParsedRunRecord,
  ReceiptSummary,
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

export type BoardColumnId = "backlog" | "in_progress" | "verifying" | "waiting" | "shipped";

export interface BoardColumnSpec {
  id: BoardColumnId;
  label: string;
  stages: readonly TicketStage[];
}

export const BOARD_COLUMNS: readonly BoardColumnSpec[] = [
  { id: "backlog", label: "Backlog", stages: ["intake", "researching"] },
  { id: "in_progress", label: "In Progress", stages: ["implementing"] },
  {
    id: "verifying",
    label: "Review & Verify",
    stages: ["verifying", "reviewing", "holdout_testing", "releasing"],
  },
  { id: "waiting", label: "Blocked / Human", stages: ["waiting_human", "rejected"] },
  { id: "shipped", label: "Live", stages: ["live"] },
] as const;

export function getEventMessage(ev: Pick<LedgerEvent, "message" | "payload">): string {
  return ev.message || ev.payload || "";
}

// biome-ignore lint/suspicious/noControlCharactersInRegex: intentional ANSI escape sequence stripping
const ANSI_PATTERN = /\u001b\[[0-9;]*[a-zA-Z]/g;

export function stripAnsi(input: string): string {
  return input.replace(ANSI_PATTERN, "");
}

function inferMetaFromRunId(runId: string): { stage: string; ticket_id: string } {
  const clean = runId.replace(/\.json$/i, "");
  const ticketMatch = clean.match(/([A-Z0-9]+-T\d+)/);
  const ticket_id = ticketMatch ? (ticketMatch[1] ?? "") : "";
  const firstDash = clean.indexOf("-");
  const stage = firstDash > 0 ? clean.slice(0, firstDash) : "run";
  return { stage, ticket_id };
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
    stdout: stripAnsi(raw),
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

export function formatDuration(ms: number | null | undefined): string {
  if (ms === null || ms === undefined) return "—";
  if (ms < 1000) return `${ms}ms`;
  const secs = ms / 1000;
  if (secs < 60) return `${secs.toFixed(1)}s`;
  const mins = Math.floor(secs / 60);
  const rem = Math.round(secs % 60);
  return `${mins}m ${rem}s`;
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
