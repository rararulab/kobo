import type { AgentProfile, TelemetrySnapshot, Ticket, TicketStage } from "./types";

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
    receipts: [],
  };
}
