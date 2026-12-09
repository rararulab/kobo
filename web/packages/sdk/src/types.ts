import type { AgentConnectReport } from "./agent-connect";

export type TicketKind = "feature" | "bug" | "research" | "incident" | "maintenance" | "bootstrap";

export type TicketStage =
  | "queued"
  | "researching"
  | "implementing"
  | "verifying"
  | "reviewing"
  | "holdout"
  | "releasing"
  | "live"
  | "waiting_human"
  | "failed"
  | "cancelled";

export type GateStatus = "pending" | "approved" | "rejected";
/** `promote_live` has no ticket: approving it opens the kobo-gitops PR that puts a venture live.
 *  `plan_approval` has no ticket either: it holds the tickets one planner intake created
 *  (`Ticket.plan_gate_id`); approving starts them, rejecting cancels them. */
export type GateCategory =
  | "billing_budget"
  | "external_auth_domain"
  | "destructive_op"
  | "compliance_security"
  | "strategic_decision"
  | "promote_live"
  | "plan_approval";
export type IncidentSeverity = "p0" | "p1" | "p2";
export type IncidentStatus = "open" | "mitigating" | "resolved";

export interface Project {
  id: string;
  name: string;
  repo_path: string;
  active_sha: string;
  previous_good_sha: string;
  budget_cents: number;
  spent_cents: number;
  verify_cmd: string;
  holdout_cmd: string;
  cloud_target: string;
  /** GitHub "owner/name"; empty when the project is not on GitHub. */
  repo_slug?: string;
  /** One line on what the project is; empty or absent when nobody wrote one. */
  description?: string;
  /** Toolchain: "zig", "rust", "go", "ts"; empty when unknown. */
  stack?: string;
  /** Comma-separated repo paths the project's agents must read. */
  agent_docs?: string;
  /** UTC-day spend cap: null = default ($20 for ventures, none for META), 0 = no cap. */
  daily_cap_cents?: number | null;
  /** Spend on `spend_day` (days since the unix epoch, UTC). */
  day_spent_cents?: number;
  spend_day?: number;
  auto_merge_releases?: boolean;
  /** Days paper must run one release incident-free before a `promote_live` gate opens. */
  promote_after_days?: number;
  blueprint?: {
    max_research_rounds?: number;
    max_verify_retries?: number;
    default_ticket_budget_cents?: number;
    /** Over budget only notifies instead of parking the ticket. */
    soft_budget?: boolean;
  };
  created_at?: number;
}

export type ReleaseStatus = "queued" | "released" | "rejected" | "rolled_back" | "rollback_failed";

/** A ledger release. `ticket_id === "PAPER"` records the tag a venture's paper deploy follows. */
export interface ReleaseReceipt {
  release_id: string;
  project_id: string;
  ticket_id: string;
  candidate_sha: string;
  active_sha: string;
  status: ReleaseStatus;
  note: string;
  created_at?: number;
}

export interface Ticket {
  id: string;
  project_id: string;
  title: string;
  brief: string;
  kind: TicketKind;
  stage: TicketStage;
  priority: number;
  budget_cents: number;
  spent_cents: number;
  verify_retries: number;
  research_rounds: number;
  candidate_sha: string;
  verified_sha: string;
  reviewed_sha: string;
  holdout_sha: string;
  /** Ticket ids that must be live before this one starts. */
  blocked_by?: string[];
  /** The `plan_approval` gate this planned ticket waits behind ("" = none). */
  plan_gate_id?: string;
  /** Human comments (platform or GitHub) carried into the next implement prompt. */
  human_feedback?: string;
  next_step?: string;
  /** Delivery trail, each empty (or 0) until that step happens. */
  issue_url?: string;
  /** The work branch, `factory/<ticket id>`. */
  branch?: string;
  pr_url?: string;
  pr_number?: number;
  /** The ledger release receipt (`REL-N`) the ticket went live in. */
  release_id?: string;
  /** What that release deployed: the commit SHA. */
  deployed_version?: string;
  created_at?: number;
  /** Unix s of the last stage change or spend. */
  updated_at?: number;
}

export interface HumanGate {
  id: string;
  project_id: string;
  ticket_id: string;
  category: GateCategory;
  prompt: string;
  status: GateStatus;
  resolution_note: string;
  created_at?: number;
  /** Unix s; 0 while pending. */
  resolved_at?: number;
}

export interface Incident {
  id: string;
  project_id: string;
  fingerprint: string;
  release_sha: string;
  severity: IncidentSeverity;
  status: IncidentStatus;
  summary: string;
  occurrences: number;
  linked_ticket_id: string;
}

export interface LedgerSnapshot {
  version: number;
  projects: Project[];
  tickets: Ticket[];
  gates: HumanGate[];
  incidents: Incident[];
  research?: unknown[];
  knowledge?: unknown[];
  releases?: ReleaseReceipt[];
}

export interface AgentProfile {
  id: string;
  kind: string;
  bin: string;
  model: string;
  approval_mode: string;
  print_timeout: string;
  cooldown_secs: number;
  cooldown_until: number;
  /** "<auth|quota|missing>: <detail>" after an agent-health failure; empty once a run passes. */
  unavailable_reason?: string;
  /** The login directory, for several accounts at one provider; "" is the default one. */
  account_dir?: string;
  enabled: boolean;
}

export interface AgentAlert {
  profile_id: string;
  kind: string;
  category: "auth" | "quota" | "missing" | "misconfigured" | "other";
  detail: string;
  /** What a human has to do on the node; empty when it heals on its own (quota). */
  fix: string;
  /** Unix s when the gateway retries it (0 = already eligible). */
  retry_at: number;
}

export interface RoutingGroup {
  name: string;
  strategy: string;
  cursor: number;
  members: string[];
}

export interface GatewaySnapshot {
  version: number;
  profiles: AgentProfile[];
  groups: RoutingGroup[];
}

export interface SelfUpgradeState {
  consecutive_failures: number;
  frozen: boolean;
  upgrades_succeeded: number;
  upgrades_rolled_back: number;
  last_good_sha: string;
  last_attempt_sha?: string;
}

export interface LedgerEvent {
  seq: number;
  timestamp: number;
  kind: string;
  actor: string;
  project_id: string;
  entity_id: string;
  message?: string;
  payload?: string;
}

export interface ActiveRunRecord {
  run_id: string;
  command: string;
  started_at: number;
  elapsed_ms: number;
  stdout_tail: string;
  stderr_tail: string;
}

/** One thing an agent did during a run (`GET /api/v1/runs/steps`). */
export interface RunStep {
  kind: "text" | "thinking" | "tool" | "output";
  /** Pairs a `tool` with its `output`. */
  id: string;
  /** The tool's name. */
  name: string;
  text: string;
  failed: boolean;
  /** Done by a subagent. */
  sub: boolean;
}

export interface RunStepRow {
  seq: number;
  at: number;
  step: RunStep;
}

export interface RunRecord {
  run_id: string;
  command: string;
  /** Absent from older backends. */
  started_at?: number;
  exit_code: number;
  duration_ms: number;
  stdout: string;
  stderr: string;
  file_name: string;
  size_bytes: number;
}

export interface ParsedRunRecord {
  run_id: string;
  started_at?: number;
  file_name: string;
  size_bytes: number;
  command: string;
  exit_code: number | null;
  duration_ms: number | null;
  stdout: string;
  stderr: string;
  stage: string;
  ticket_id: string;
}

export interface UsageRecord {
  timestamp: number;
  run_id: string;
  group: string;
  profile_id: string;
  agent_kind: string;
  model: string;
  attempt: number;
  exit_code: number;
  passed: boolean;
  rate_limited: boolean;
  duration_ms: number;
  receipt_path: string;
  /** Billed cost, or a duration estimate when `estimated`. */
  cost_cents?: number;
  estimated?: boolean;
  project_id?: string;
}

/** `GET /api/v1/spend?days=N`: one UTC day's spend for one project. */
export interface SpendDayProject {
  day: string;
  project_id: string;
  cents: number;
  estimated_cents: number;
}

export interface SpendProfileTotal {
  profile_id: string;
  agent_kind: string;
  cents: number;
  estimated_cents: number;
  attempts: number;
}

export interface SpendReport {
  days: number;
  /** First second of the window (unix, UTC midnight). */
  since: number;
  total_cents: number;
  estimated_cents: number;
  /** Fraction (0..1) of `total_cents` that is a duration estimate, not a billed cost. */
  estimated_share: number;
  by_day: SpendDayProject[];
  by_profile: SpendProfileTotal[];
}

export interface ReceiptSummary {
  name: string;
  size_bytes: number;
  tail: string;
}

export interface NodeSummary {
  name: string;
  timestamp: number;
  state_dir?: string;
}

export interface TelemetrySnapshot {
  node: NodeSummary;
  ledger: LedgerSnapshot;
  gateway: GatewaySnapshot;
  /** Per-profile k8s connection (CLI, secret, login dir), saved once a cycle; null before the first. */
  agent_connect?: AgentConnectReport | null;
  self_upgrade: SelfUpgradeState;
  events: LedgerEvent[];
  usage: UsageRecord[];
  active_runs: ActiveRunRecord[];
  runs: RunRecord[];
  receipts: ReceiptSummary[];
  /** Unexpired worker leases: which worker owns which ticket, until when (unix s). */
  leases: TicketLease[];
  /** Newest planner requests ("Ask Planner"), pending until an agent runs them. */
  intake_jobs: IntakeJob[];
  /** Per-project counts over all planner requests; absent from older nodes. */
  requirements?: RequirementCounts[];
  /** Set by the worker when the live API is down and this is the node's last pushed snapshot. */
  source?: { mode: "snapshot"; reason: string };
}

/** `GET /api/v1/tickets/:id`: the ticket and its own newest events (up to 200). */
export interface TicketDetail {
  ticket: Ticket;
  events: LedgerEvent[];
}

export interface TicketLease {
  ticket_id: string;
  owner: string;
  expires_at: number;
}

export interface RequirementCounts {
  project_id: string;
  total: number;
  /** Planned, and every ticket that was not cancelled is live. */
  done: number;
  /** Waiting for the planner, or being planned. */
  planning: number;
}

export interface IntakeJob {
  id: number;
  project_id: string;
  requirement: string;
  actor: string;
  status: "pending" | "running" | "done" | "failed";
  /** Comma-separated created ticket ids when done, error name when failed. */
  result: string;
  created_at: number;
}

export interface CreateTicketInput {
  project_id: string;
  title: string;
  brief: string;
  kind: TicketKind;
  priority: number;
  blocked_by?: string[];
}

export interface CommentInput {
  ticket_id: string;
  /** Plain feedback, or a command: /approve [cents], /reject, /hold, /rework <note>. */
  body: string;
}

/**
 * `POST /api/v1/tickets/actions`: founder steering of one ticket. Finished tickets refuse every
 * action (409), except `retry` on a failed one. `retry`/`resume` of a parked ticket approve its gate.
 */
export type TicketAction =
  | { action: "cancel" }
  | { action: "retry" }
  | { action: "hold" }
  | { action: "resume" }
  | { action: "set_priority"; priority: 0 | 1 | 2 | 3 }
  | { action: "edit"; title?: string; brief?: string }
  | { action: "set_budget"; budget_cents: number };

export type TicketActionInput = TicketAction & {
  ticket_id: string;
  /** Recorded on the ledger event, e.g. why the ticket was held. */
  note?: string;
};

/** A console mutation, already written to the ledger. `id` is the ticket or gate it touched. */
export interface MutationResponse {
  ok: boolean;
  op: string;
  id: string;
}

/** Planner intake runs an agent, so it is recorded as a job the loop executes. */
export interface IntakeQueuedResponse {
  queued: boolean;
  job_id: number;
}

export interface IntakeInput {
  project_id: string;
  requirement: string;
}

export interface ResolveGateInput {
  gate_id: string;
  approve: boolean;
  note: string;
  extra_budget_cents: number;
}

export interface AuthUser {
  login: string;
  name: string;
  avatar_url: string;
}

export interface AuthStatus {
  authenticated: boolean;
  oauth_configured: boolean;
  mode: "github-oauth" | "local";
  user: AuthUser | null;
}
