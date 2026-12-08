const std = @import("std");
const limits = @import("limits.zig");

pub const TicketKind = enum {
    feature,
    bug,
    research,
    incident,
    maintenance,
    bootstrap,
};

pub const Stage = enum {
    queued,
    researching,
    implementing,
    verifying,
    reviewing,
    holdout,
    releasing,
    live,
    waiting_human,
    failed,
    cancelled,

    pub fn isTerminal(self: Stage) bool {
        return switch (self) {
            .live, .failed, .cancelled => true,
            else => false,
        };
    }

    pub fn isRunnable(self: Stage) bool {
        return switch (self) {
            .queued, .researching, .implementing, .verifying, .reviewing, .holdout, .releasing => true,
            else => false,
        };
    }
};

pub const RunnerKind = enum {
    agy,
    codex,
    claude,
    gemini,
    shell,
};

pub const GateCategory = enum {
    billing_budget,
    external_auth_domain,
    destructive_op,
    compliance_security,
    strategic_decision,
    /// Put a venture's paper-proven release on its live (real money) deploy. Has no ticket.
    promote_live,
    /// Start the tickets one planner intake created. Has no ticket: the planned tickets point at
    /// it (`Ticket.plan_gate_id`); approving releases them, rejecting cancels them.
    plan_approval,
};

pub const GateStatus = enum {
    pending,
    approved,
    rejected,
};

pub const Severity = enum {
    p0,
    p1,
    p2,
};

pub const ReleaseStatus = enum {
    queued,
    released,
    rejected,
    rolled_back,
    rollback_failed,
};

pub const IncidentStatus = enum {
    open,
    mitigated,
    resolved,
};

pub const BlueprintConfig = struct {
    max_verify_retries: u32 = 2,
    max_research_rounds: u32 = 2,
    default_ticket_budget_cents: u64 = 5000,
    /// Opt-out of the hard cap: an over-budget ticket only notifies and keeps running. Off by
    /// default (it replaced `hard_budget_cap`, which defaulted to soft and was persisted as such).
    soft_budget: bool = false,
    implementer_runner: RunnerKind = .agy,
    reviewer_runner: RunnerKind = .codex,
    researcher_runner: RunnerKind = .agy,
    /// Planner-created tickets start without a human `plan_approval` gate. Off by default; the
    /// home project (Kobo itself) turns it on to keep its autonomy.
    auto_approve_plans: bool = false,
};

pub const Project = struct {
    id: []const u8,
    name: []const u8,
    repo_path: []const u8,
    /// GitHub "owner/name" for per-project CI and issue sync; "" = not on GitHub (or Kobo itself).
    repo_slug: []const u8 = "",
    /// One line on what the project is (`validDescription`); "" = none.
    description: []const u8 = "",
    cloud_target: []const u8 = "multi-cloud-gitops",
    budget_cents: u64 = 100_000,
    spent_cents: u64 = 0,
    /// Daily spend cap (UTC day): null = default (`engine/budget.zig`), 0 = no cap.
    daily_cap_cents: ?u64 = null,
    /// Spend on `spend_day` (days since the unix epoch, UTC).
    day_spent_cents: u64 = 0,
    spend_day: i64 = 0,
    /// The UTC day the daily-cap event was last recorded, so it is logged once per day.
    cap_event_day: i64 = 0,
    active_sha: []const u8 = "",
    previous_good_sha: []const u8 = "",
    verify_cmd: []const u8 = "zig build check",
    holdout_cmd: []const u8 = "./holdout/verify.sh",
    gitops_deploy_cmd: []const u8 = "",
    gitops_rollback_cmd: []const u8 = "",
    /// Comma-separated repo paths the project's agents must read (e.g. "AGENTS.md,README.md").
    /// Empty: Kobo's docs for the control plane, the repo's README for anything else.
    agent_docs: []const u8 = "",
    /// The project's toolchain ("zig", "rust", "go", "ts"); empty when unknown.
    stack: []const u8 = "",
    /// Merge the project's release-please PRs every coordinator cycle (`venture_io.mergeReleasePrs`).
    auto_merge_releases: bool = true,
    /// Days paper must run one release, incident-free, before a `promote_live` gate opens.
    promote_after_days: u32 = 3,
    blueprint: BlueprintConfig = .{},
    created_at: i64 = 0,
};

/// One line of UTF-8 within `max_project_description_bytes`; "" (no description) is valid.
pub fn validDescription(s: []const u8) bool {
    if (s.len > limits.max_project_description_bytes or !std.unicode.utf8ValidateSlice(s)) return false;
    for (s) |c| if (std.ascii.isControl(c)) return false;
    return true;
}

pub const Ticket = struct {
    id: []const u8,
    project_id: []const u8,
    title: []const u8,
    brief: []const u8,
    kind: TicketKind = .feature,
    stage: Stage = .queued,
    owner: []const u8 = "orchestrator",
    priority: u8 = 2,
    verify_retries: u32 = 0,
    release_retries: u32 = 0,
    /// Set while the release waits for GitHub Actions to start jobs again (`engine/ci_outage.zig`).
    release_hold_until: i64 = 0,
    research_rounds: u32 = 0,
    budget_cents: u64 = 500,
    spent_cents: u64 = 0,
    candidate_sha: []const u8 = "",
    verified_sha: []const u8 = "",
    reviewed_sha: []const u8 = "",
    holdout_sha: []const u8 = "",
    last_error: []const u8 = "",
    next_step: []const u8 = "",
    evidence_url: []const u8 = "",
    /// Ticket ids that must reach `.live` before the scheduler claims this ticket.
    blocked_by: []const []const u8 = &.{},
    /// The `plan_approval` gate holding this planner-created ticket ("" = none). The scheduler
    /// skips the ticket while that gate is pending.
    plan_gate_id: []const u8 = "",
    /// Trusted human comments (GitHub) carried into the next implement prompt; newest last, capped.
    human_feedback: []const u8 = "",
    /// createdAt (ISO-8601) of the newest GitHub comment already applied to this ticket.
    feedback_cursor: []const u8 = "",
    /// Lifecycle label last applied to the ticket's GitHub issue (`engine/github.zig`), so a label
    /// is changed and a progress comment posted only when the stage group moves.
    issue_label: []const u8 = "",
    /// Delivery trail (`engine/delivery.zig`): the GitHub issue, the work branch, the PR, and the
    /// release receipt + version the ticket went live in. Empty/0 until that step happens.
    issue_url: []const u8 = "",
    branch: []const u8 = "",
    pr_url: []const u8 = "",
    pr_number: u32 = 0,
    release_id: []const u8 = "",
    deployed_version: []const u8 = "",
    created_at: i64 = 0,
    updated_at: i64 = 0,
};

pub const ResearchRecord = struct {
    id: []const u8,
    project_id: []const u8,
    ticket_id: []const u8,
    question: []const u8,
    hypothesis: []const u8,
    poc_command: []const u8,
    poc_passed: bool,
    decision: []const u8,
    adr_path: []const u8,
    created_at: i64 = 0,
};

pub const KnowledgeEntry = struct {
    id: []const u8,
    project_id: []const u8,
    title: []const u8,
    summary: []const u8,
    source: []const u8,
    created_at: i64 = 0,
};

pub const ReleaseReceipt = struct {
    release_id: []const u8,
    project_id: []const u8,
    ticket_id: []const u8,
    candidate_sha: []const u8,
    active_sha: []const u8,
    status: ReleaseStatus,
    note: []const u8,
    created_at: i64 = 0,
};

pub const Incident = struct {
    id: []const u8,
    project_id: []const u8,
    fingerprint: []const u8,
    release_sha: []const u8,
    severity: Severity,
    status: IncidentStatus,
    summary: []const u8,
    occurrences: u32 = 1,
    ticket_id: []const u8 = "",
    rollback_release_id: []const u8 = "",
    created_at: i64 = 0,
    updated_at: i64 = 0,
};

pub const HumanGate = struct {
    id: []const u8,
    project_id: []const u8,
    ticket_id: []const u8,
    category: GateCategory,
    status: GateStatus = .pending,
    prompt: []const u8,
    resolution_note: []const u8 = "",
    created_at: i64 = 0,
    resolved_at: i64 = 0,
};

pub const LedgerEvent = struct {
    seq: u64,
    timestamp: i64,
    kind: []const u8,
    actor: []const u8,
    project_id: []const u8,
    entity_id: []const u8,
    message: []const u8,
};

pub const LedgerSnapshot = struct {
    version: u32 = 1,
    next_seq: u64 = 1,
    next_ticket_num: u64 = 1,
    next_research_num: u64 = 1,
    next_knowledge_num: u64 = 1,
    next_release_num: u64 = 1,
    next_incident_num: u64 = 1,
    next_gate_num: u64 = 1,
    projects: []const Project = &.{},
    tickets: []const Ticket = &.{},
    research: []const ResearchRecord = &.{},
    knowledge: []const KnowledgeEntry = &.{},
    releases: []const ReleaseReceipt = &.{},
    incidents: []const Incident = &.{},
    gates: []const HumanGate = &.{},
};

pub fn stageFromString(s: []const u8) ?Stage {
    return std.meta.stringToEnum(Stage, s);
}

pub fn ticketKindFromString(s: []const u8) ?TicketKind {
    return std.meta.stringToEnum(TicketKind, s);
}

pub fn runnerKindFromString(s: []const u8) ?RunnerKind {
    return std.meta.stringToEnum(RunnerKind, s);
}

pub fn gateCategoryFromString(s: []const u8) ?GateCategory {
    return std.meta.stringToEnum(GateCategory, s);
}

pub fn severityFromString(s: []const u8) ?Severity {
    return std.meta.stringToEnum(Severity, s);
}

test "a project stored before agent_docs/stack existed still loads, with both empty" {
    const old = "{\"id\":\"V\",\"name\":\"v\",\"repo_path\":\"/w/v\",\"gitops_deploy_cmd\":\"\"}";
    const parsed = try std.json.parseFromSlice(Project, std.testing.allocator, old, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("", parsed.value.agent_docs);
    try std.testing.expectEqualStrings("", parsed.value.stack);
}

test "a project stored before auto_approve_plans existed loads with plan approval required" {
    const old = "{\"id\":\"V\",\"name\":\"v\",\"repo_path\":\"/w/v\",\"blueprint\":{\"max_verify_retries\":2}}";
    const parsed = try std.json.parseFromSlice(Project, std.testing.allocator, old, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.blueprint.auto_approve_plans);
}

test "a ticket stored before the delivery fields existed still loads, with an empty trail" {
    const old = "{\"id\":\"T-1\",\"project_id\":\"P\",\"title\":\"[GH#4] x\",\"brief\":\"b\",\"stage\":\"live\",\"evidence_url\":\"/s/runs/r.log\"}";
    const parsed = try std.json.parseFromSlice(Ticket, std.testing.allocator, old, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(Stage.live, parsed.value.stage);
    try std.testing.expectEqualStrings("", parsed.value.pr_url);
    try std.testing.expectEqual(@as(u32, 0), parsed.value.pr_number);
    try std.testing.expectEqualStrings("", parsed.value.issue_url);
    try std.testing.expectEqualStrings("", parsed.value.release_id);
}

test "stage helpers" {
    try std.testing.expect(Stage.live.isTerminal());
    try std.testing.expect(!Stage.implementing.isTerminal());
    try std.testing.expect(Stage.verifying.isRunnable());
    try std.testing.expect(!Stage.waiting_human.isRunnable());
    try std.testing.expectEqual(Stage.researching, stageFromString("researching").?);
}
