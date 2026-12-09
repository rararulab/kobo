const std = @import("std");
const Allocator = std.mem.Allocator;
const limits = @import("limits.zig");
const model = @import("model.zig");

/// 100% Sans-I/O In-Memory Domain Ledger.
/// ZERO `std.Io`, ZERO `std.fs`, ZERO file paths, ZERO syscalls.
/// Disk persistence and wall-clock time injection live exclusively in `src/runtime/store.zig`.
pub const Ledger = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    clock_unix: i64 = 0,

    next_seq: u64 = 1,
    next_ticket_num: u64 = 1,
    next_research_num: u64 = 1,
    next_knowledge_num: u64 = 1,
    next_release_num: u64 = 1,
    next_incident_num: u64 = 1,
    next_gate_num: u64 = 1,

    projects: std.ArrayList(model.Project) = .empty,
    tickets: std.ArrayList(model.Ticket) = .empty,
    research: std.ArrayList(model.ResearchRecord) = .empty,
    knowledge: std.ArrayList(model.KnowledgeEntry) = .empty,
    releases: std.ArrayList(model.ReleaseReceipt) = .empty,
    incidents: std.ArrayList(model.Incident) = .empty,
    gates: std.ArrayList(model.HumanGate) = .empty,
    pending_events: std.ArrayList(model.LedgerEvent) = .empty,

    pub fn init(gpa: Allocator) Ledger {
        return .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
    }

    pub fn deinit(self: *Ledger) void {
        self.projects.deinit(self.gpa);
        self.tickets.deinit(self.gpa);
        self.research.deinit(self.gpa);
        self.knowledge.deinit(self.gpa);
        self.releases.deinit(self.gpa);
        self.incidents.deinit(self.gpa);
        self.gates.deinit(self.gpa);
        self.pending_events.deinit(self.gpa);
        self.arena.deinit();
    }

    pub fn nowUnix(self: *const Ledger) i64 {
        return self.clock_unix;
    }

    pub fn setClock(self: *Ledger, unix_sec: i64) void {
        self.clock_unix = unix_sec;
    }

    pub fn dupeStr(self: *Ledger, s: []const u8) ![]const u8 {
        return self.arena.allocator().dupe(u8, s);
    }

    pub fn fmtStr(self: *Ledger, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), fmt, args);
    }

    pub fn loadSnapshotBytes(self: *Ledger, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        const snap = try std.json.parseFromSliceLeaky(
            model.LedgerSnapshot,
            self.arena.allocator(),
            bytes,
            .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
        );

        self.next_seq = snap.next_seq;
        self.next_ticket_num = snap.next_ticket_num;
        self.next_research_num = snap.next_research_num;
        self.next_knowledge_num = snap.next_knowledge_num;
        self.next_release_num = snap.next_release_num;
        self.next_incident_num = snap.next_incident_num;
        self.next_gate_num = snap.next_gate_num;

        self.projects.clearRetainingCapacity();
        try self.projects.appendSlice(self.gpa, snap.projects);
        self.tickets.clearRetainingCapacity();
        try self.tickets.appendSlice(self.gpa, snap.tickets);
        self.research.clearRetainingCapacity();
        try self.research.appendSlice(self.gpa, snap.research);
        self.knowledge.clearRetainingCapacity();
        try self.knowledge.appendSlice(self.gpa, snap.knowledge);
        self.releases.clearRetainingCapacity();
        try self.releases.appendSlice(self.gpa, snap.releases);
        self.incidents.clearRetainingCapacity();
        try self.incidents.appendSlice(self.gpa, snap.incidents);
        self.gates.clearRetainingCapacity();
        try self.gates.appendSlice(self.gpa, snap.gates);
    }

    pub fn snapshot(self: *const Ledger) model.LedgerSnapshot {
        return .{
            .version = 1,
            .next_seq = self.next_seq,
            .next_ticket_num = self.next_ticket_num,
            .next_research_num = self.next_research_num,
            .next_knowledge_num = self.next_knowledge_num,
            .next_release_num = self.next_release_num,
            .next_incident_num = self.next_incident_num,
            .next_gate_num = self.next_gate_num,
            .projects = self.projects.items,
            .tickets = self.tickets.items,
            .research = self.research.items,
            .knowledge = self.knowledge.items,
            .releases = self.releases.items,
            .incidents = self.incidents.items,
            .gates = self.gates.items,
        };
    }

    pub fn serializeJsonAlloc(self: *const Ledger, gpa: Allocator) ![]u8 {
        return std.json.Stringify.valueAlloc(gpa, self.snapshot(), .{ .whitespace = .indent_2 });
    }

    /// Compact snapshot for telemetry: only the newest `keep` research/knowledge/release records
    /// (the console never lists history; they were 2/3 of a 600 KB push).
    pub fn serializeTelemetryJsonAlloc(self: *const Ledger, gpa: Allocator, keep: usize) ![]u8 {
        var snap = self.snapshot();
        snap.research = snap.research[snap.research.len -| keep..];
        snap.knowledge = snap.knowledge[snap.knowledge.len -| keep..];
        snap.releases = snap.releases[snap.releases.len -| keep..];
        return std.json.Stringify.valueAlloc(gpa, snap, .{});
    }

    pub fn appendEvent(
        self: *Ledger,
        kind: []const u8,
        actor: []const u8,
        project_id: []const u8,
        entity_id: []const u8,
        message: []const u8,
    ) !void {
        const ev: model.LedgerEvent = .{
            .seq = self.next_seq,
            .timestamp = self.clock_unix,
            .kind = try self.dupeStr(kind),
            .actor = try self.dupeStr(actor),
            .project_id = try self.dupeStr(project_id),
            .entity_id = try self.dupeStr(entity_id),
            .message = try self.dupeStr(message),
        };
        self.next_seq += 1;
        try self.pending_events.append(self.gpa, ev);
    }

    /// Serializes queued events without dropping them, so a rolled-back save keeps them.
    pub fn pendingEventsJsonlAlloc(self: *const Ledger, gpa: Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        for (self.pending_events.items) |ev| {
            const line = try std.json.Stringify.valueAlloc(gpa, ev, .{});
            defer gpa.free(line);
            try out.appendSlice(gpa, line);
            try out.append(gpa, '\n');
        }
        return out.toOwnedSlice(gpa);
    }

    pub fn drainPendingEventsJsonlAlloc(self: *Ledger, gpa: Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        for (self.pending_events.items) |ev| {
            const line = try std.json.Stringify.valueAlloc(gpa, ev, .{});
            defer gpa.free(line);
            try out.appendSlice(gpa, line);
            try out.append(gpa, '\n');
        }
        self.pending_events.clearRetainingCapacity();
        return out.toOwnedSlice(gpa);
    }

    pub fn findProject(self: *Ledger, id: []const u8) ?*model.Project {
        for (self.projects.items) |*p| {
            if (std.mem.eql(u8, p.id, id)) return p;
        }
        return null;
    }

    pub fn findProjectConst(self: *const Ledger, id: []const u8) ?*const model.Project {
        for (self.projects.items) |*p| {
            if (std.mem.eql(u8, p.id, id)) return p;
        }
        return null;
    }

    pub fn findTicket(self: *Ledger, id: []const u8) ?*model.Ticket {
        for (self.tickets.items) |*t| {
            if (std.mem.eql(u8, t.id, id)) return t;
        }
        return null;
    }

    pub fn findTicketConst(self: *const Ledger, id: []const u8) ?*const model.Ticket {
        for (self.tickets.items) |*t| if (std.mem.eql(u8, t.id, id)) return t;
        return null;
    }

    pub fn setBlockedBy(self: *Ledger, ticket_id: []const u8, deps: []const []const u8) !void {
        if (deps.len > limits.max_ticket_deps) return error.InvalidRequest;
        for (deps) |d| if (std.mem.eql(u8, d, ticket_id)) return error.InvalidRequest;
        const t = self.findTicket(ticket_id) orelse return error.TicketNotFound;
        const owned = try self.arena.allocator().alloc([]const u8, deps.len);
        for (deps, owned) |d, *o| o.* = try self.dupeStr(d);
        t.blocked_by = owned;
    }

    pub fn findGate(self: *Ledger, id: []const u8) ?*model.HumanGate {
        for (self.gates.items) |*g| {
            if (std.mem.eql(u8, g.id, id)) return g;
        }
        return null;
    }

    pub fn findIncident(self: *Ledger, id: []const u8) ?*model.Incident {
        for (self.incidents.items) |*inc| {
            if (std.mem.eql(u8, inc.id, id)) return inc;
        }
        return null;
    }

    pub fn findOpenIncident(
        self: *Ledger,
        project_id: []const u8,
        fingerprint: []const u8,
        release_sha: []const u8,
    ) ?*model.Incident {
        for (self.incidents.items) |*inc| {
            if (inc.status != .resolved and
                std.mem.eql(u8, inc.project_id, project_id) and
                std.mem.eql(u8, inc.fingerprint, fingerprint) and
                std.mem.eql(u8, inc.release_sha, release_sha))
            {
                return inc;
            }
        }
        return null;
    }

    pub fn registerProject(self: *Ledger, input: model.Project) !*model.Project {
        limits.assert(input.id.len > 0);
        limits.assert(input.budget_cents <= limits.max_budget_cents);
        limits.assert(model.validDescription(input.description));
        limits.assert(input.promote_after_days >= 1 and input.promote_after_days <= limits.max_promote_days);
        if (self.findProject(input.id)) |existing| {
            existing.name = try self.dupeStr(input.name);
            existing.repo_path = try self.dupeStr(input.repo_path);
            if (input.repo_slug.len > 0) existing.repo_slug = try self.dupeStr(input.repo_slug);
            // Registering or adopting again without one keeps it; the API clears it.
            if (input.description.len > 0) existing.description = try self.dupeStr(input.description);
            existing.cloud_target = try self.dupeStr(input.cloud_target);
            existing.budget_cents = input.budget_cents;
            existing.daily_cap_cents = input.daily_cap_cents;
            existing.verify_cmd = try self.dupeStr(input.verify_cmd);
            existing.holdout_cmd = try self.dupeStr(input.holdout_cmd);
            existing.gitops_deploy_cmd = try self.dupeStr(input.gitops_deploy_cmd);
            existing.gitops_rollback_cmd = try self.dupeStr(input.gitops_rollback_cmd);
            existing.agent_docs = try self.dupeStr(input.agent_docs);
            existing.stack = try self.dupeStr(input.stack);
            existing.auto_merge_releases = input.auto_merge_releases;
            existing.promote_after_days = input.promote_after_days;
            existing.blueprint = input.blueprint;
            try self.appendEvent("project.updated", "system", existing.id, existing.id, existing.name);
            return existing;
        }

        const p: model.Project = .{
            .id = try self.dupeStr(input.id),
            .name = try self.dupeStr(input.name),
            .repo_path = try self.dupeStr(input.repo_path),
            .repo_slug = try self.dupeStr(input.repo_slug),
            .description = try self.dupeStr(input.description),
            .cloud_target = try self.dupeStr(input.cloud_target),
            .budget_cents = input.budget_cents,
            .spent_cents = input.spent_cents,
            .daily_cap_cents = input.daily_cap_cents,
            .active_sha = try self.dupeStr(input.active_sha),
            .previous_good_sha = try self.dupeStr(input.previous_good_sha),
            .verify_cmd = try self.dupeStr(input.verify_cmd),
            .holdout_cmd = try self.dupeStr(input.holdout_cmd),
            .gitops_deploy_cmd = try self.dupeStr(input.gitops_deploy_cmd),
            .gitops_rollback_cmd = try self.dupeStr(input.gitops_rollback_cmd),
            .agent_docs = try self.dupeStr(input.agent_docs),
            .stack = try self.dupeStr(input.stack),
            .auto_merge_releases = input.auto_merge_releases,
            .promote_after_days = input.promote_after_days,
            .blueprint = input.blueprint,
            .created_at = self.clock_unix,
        };
        limits.assert(self.projects.items.len < limits.max_projects);
        try self.projects.append(self.gpa, p);
        try self.appendEvent("project.registered", "system", p.id, p.id, p.name);
        return &self.projects.items[self.projects.items.len - 1];
    }

    pub fn createTicket(
        self: *Ledger,
        project_id: []const u8,
        title: []const u8,
        brief: []const u8,
        kind: model.TicketKind,
        priority: u8,
        budget_cents_override: ?u64,
    ) !*model.Ticket {
        // Titles come from API bodies, MCP calls and model-written plans: refuse, don't assert.
        if (title.len == 0) return error.InvalidRequest;
        limits.assert(self.tickets.items.len < limits.max_tickets);
        const proj = self.findProjectConst(project_id) orelse return error.ProjectNotFound;
        const id = try self.fmtStr("{s}-T{d}", .{ proj.id, self.next_ticket_num });
        self.next_ticket_num += 1;

        const now = self.clock_unix;
        const t: model.Ticket = .{
            .id = id,
            .project_id = proj.id,
            .title = try self.dupeStr(title),
            .brief = try self.dupeStr(brief),
            .kind = kind,
            .stage = .queued,
            .owner = try self.dupeStr("orchestrator"),
            .priority = priority,
            .budget_cents = budget_cents_override orelse proj.blueprint.default_ticket_budget_cents,
            .next_step = try self.dupeStr(if (kind == .research) "Execute time-boxed research and PoC" else "Start blueprint execution"),
            .created_at = now,
            .updated_at = now,
        };
        try self.tickets.append(self.gpa, t);
        try self.appendEvent("ticket.created", "orchestrator", proj.id, id, t.title);
        return &self.tickets.items[self.tickets.items.len - 1];
    }

    pub fn recordResearch(
        self: *Ledger,
        project_id: []const u8,
        ticket_id: []const u8,
        question: []const u8,
        hypothesis: []const u8,
        poc_command: []const u8,
        poc_passed: bool,
        decision: []const u8,
        adr_path: []const u8,
    ) !*model.ResearchRecord {
        const id = try self.fmtStr("R-{d}", .{self.next_research_num});
        self.next_research_num += 1;

        const rec: model.ResearchRecord = .{
            .id = id,
            .project_id = try self.dupeStr(project_id),
            .ticket_id = try self.dupeStr(ticket_id),
            .question = try self.dupeStr(question),
            .hypothesis = try self.dupeStr(hypothesis),
            .poc_command = try self.dupeStr(poc_command),
            .poc_passed = poc_passed,
            .decision = try self.dupeStr(decision),
            .adr_path = try self.dupeStr(adr_path),
            .created_at = self.clock_unix,
        };
        try self.research.append(self.gpa, rec);
        try self.appendEvent("research.recorded", "researcher", rec.project_id, rec.id, rec.decision);
        return &self.research.items[self.research.items.len - 1];
    }

    pub fn recordKnowledge(
        self: *Ledger,
        project_id: []const u8,
        title: []const u8,
        summary: []const u8,
        source: []const u8,
    ) !*model.KnowledgeEntry {
        const id = try self.fmtStr("K-{d}", .{self.next_knowledge_num});
        self.next_knowledge_num += 1;

        const entry: model.KnowledgeEntry = .{
            .id = id,
            .project_id = try self.dupeStr(project_id),
            .title = try self.dupeStr(title),
            .summary = try self.dupeStr(summary),
            .source = try self.dupeStr(source),
            .created_at = self.clock_unix,
        };
        try self.knowledge.append(self.gpa, entry);
        try self.appendEvent("knowledge.recorded", "archivist", entry.project_id, entry.id, entry.title);
        return &self.knowledge.items[self.knowledge.items.len - 1];
    }

    pub fn recordRelease(
        self: *Ledger,
        project_id: []const u8,
        ticket_id: []const u8,
        candidate_sha: []const u8,
        active_sha: []const u8,
        status: model.ReleaseStatus,
        note: []const u8,
    ) !*model.ReleaseReceipt {
        const id = try self.fmtStr("REL-{d}", .{self.next_release_num});
        self.next_release_num += 1;

        const r: model.ReleaseReceipt = .{
            .release_id = id,
            .project_id = try self.dupeStr(project_id),
            .ticket_id = try self.dupeStr(ticket_id),
            .candidate_sha = try self.dupeStr(candidate_sha),
            .active_sha = try self.dupeStr(active_sha),
            .status = status,
            .note = try self.dupeStr(note),
            .created_at = self.clock_unix,
        };
        try self.releases.append(self.gpa, r);
        try self.appendEvent("release.recorded", "gitops", r.project_id, r.release_id, r.note);
        return &self.releases.items[self.releases.items.len - 1];
    }

    pub fn openHumanGate(
        self: *Ledger,
        project_id: []const u8,
        ticket_id: []const u8,
        category: model.GateCategory,
        prompt: []const u8,
    ) !*model.HumanGate {
        const id = try self.fmtStr("GATE-{d}", .{self.next_gate_num});
        self.next_gate_num += 1;

        const g: model.HumanGate = .{
            .id = id,
            .project_id = try self.dupeStr(project_id),
            .ticket_id = try self.dupeStr(ticket_id),
            .category = category,
            .status = .pending,
            .prompt = try self.dupeStr(prompt),
            .created_at = self.clock_unix,
        };
        try self.gates.append(self.gpa, g);

        if (self.findTicket(ticket_id)) |t| {
            t.stage = .waiting_human;
            t.next_step = try self.fmtStr("Waiting on Human Gate {s} ({s})", .{ id, @tagName(category) });
            t.updated_at = self.clock_unix;
        }
        try self.appendEvent("human_gate.opened", "orchestrator", g.project_id, g.id, g.prompt);
        return &self.gates.items[self.gates.items.len - 1];
    }

    pub fn resolveHumanGate(
        self: *Ledger,
        gate_id: []const u8,
        approve: bool,
        note: []const u8,
        extra_budget_cents: u64,
    ) !*model.HumanGate {
        const gate = self.findGate(gate_id) orelse return error.GateNotFound;
        if (gate.status != .pending) return error.GateAlreadyResolved;

        gate.status = if (approve) .approved else .rejected;
        gate.resolution_note = try self.dupeStr(note);
        gate.resolved_at = self.clock_unix;

        if (approve and extra_budget_cents > 0) {
            if (self.findProject(gate.project_id)) |p| p.budget_cents += extra_budget_cents;
            if (self.findTicket(gate.ticket_id)) |t| t.budget_cents += extra_budget_cents;
        }
        if (gate.category == .plan_approval) try self.releasePlannedTickets(gate.id, approve, note);
        if (self.findTicket(gate.ticket_id)) |t| {
            t.stage = if (approve) .implementing else .cancelled;
            if (approve) {
                t.research_rounds = 0;
                t.verify_retries = 0;
                t.release_retries = 0;
                if (gate.category == .compliance_security and t.kind != .bootstrap) {
                    t.kind = .maintenance;
                }
            }
            t.next_step = try self.fmtStr("Human Gate {s} {s}: {s}", .{ gate.id, if (approve) "approved" else "rejected", note });
            t.updated_at = self.clock_unix;
        }
        try self.appendEvent(if (approve) "human_gate.approved" else "human_gate.rejected", "founder", gate.project_id, gate.id, note);
        return gate;
    }

    /// The tickets a `plan_approval` gate held: approved, they run (the scheduler only skips
    /// tickets whose gate is pending); rejected, every one not yet finished is cancelled.
    fn releasePlannedTickets(self: *Ledger, gate_id: []const u8, approve: bool, note: []const u8) !void {
        limits.assert(gate_id.len > 0);
        for (self.tickets.items) |*t| {
            if (!std.mem.eql(u8, t.plan_gate_id, gate_id) or t.stage.isTerminal()) continue;
            if (!approve) t.stage = .cancelled;
            t.next_step = try self.fmtStr("Plan {s} {s}: {s}", .{ gate_id, if (approve) "approved" else "rejected", note });
            t.updated_at = self.clock_unix;
        }
    }

    pub fn chargeCost(self: *Ledger, project_id: []const u8, ticket_id: []const u8, cost_cents: u64) !bool {
        var exceeded = false;
        if (self.findProject(project_id)) |p| {
            p.spent_cents += cost_cents;
            if (p.spent_cents > p.budget_cents) exceeded = true;
        }
        if (self.findTicket(ticket_id)) |t| {
            t.spent_cents += cost_cents;
            t.updated_at = self.clock_unix;
            if (t.spent_cents > t.budget_cents) exceeded = true;
        }
        return exceeded;
    }
};

test "Sans-I/O in-memory ledger serializes, reloads, and resolves gates with zero disk I/O" {
    const gpa = std.testing.allocator;
    var l = Ledger.init(gpa);
    defer l.deinit();
    l.setClock(1_700_000_000);

    _ = try l.registerProject(.{ .id = "META", .name = "Kobo", .repo_path = ".", .budget_cents = 1000 });
    const t = try l.createTicket("META", "Bootstrap core", "Build", .bootstrap, 1, 200);
    _ = try l.openHumanGate("META", t.id, .billing_budget, "Approve");
    _ = try l.resolveHumanGate("GATE-1", true, "Approved +500c", 500);

    const bytes = try l.serializeJsonAlloc(gpa);
    defer gpa.free(bytes);
    const ev_jsonl = try l.drainPendingEventsJsonlAlloc(gpa);
    defer gpa.free(ev_jsonl);
    try std.testing.expect(std.mem.indexOf(u8, ev_jsonl, "human_gate.approved") != null);

    var l2 = Ledger.init(gpa);
    defer l2.deinit();
    try l2.loadSnapshotBytes(bytes);
    try std.testing.expectEqual(@as(usize, 1), l2.projects.items.len);
    try std.testing.expectEqual(@as(u64, 700), l2.findTicket("META-T1").?.budget_cents);

    const feat = try l2.createTicket("META", "Add CD workflow", "Edit .github/workflows", .feature, 1, 200);
    const sec_gate = try l2.openHumanGate("META", feat.id, .compliance_security, "Protected path edit");
    _ = try l2.resolveHumanGate(sec_gate.id, true, "Founder authorized protected path", 0);
    try std.testing.expectEqual(model.TicketKind.maintenance, l2.findTicket(feat.id).?.kind);
    try std.testing.expectEqual(@TypeOf(l2.findTicket(feat.id).?.stage).implementing, l2.findTicket(feat.id).?.stage);
}

test "telemetry snapshot keeps only the newest history records" {
    const gpa = std.testing.allocator;
    var l = Ledger.init(gpa);
    defer l.deinit();
    _ = try l.registerProject(.{ .id = "P", .name = "P", .repo_path = "." });
    for (0..5) |i| {
        var buf: [16]u8 = undefined;
        _ = try l.recordRelease("P", "P-T1", "sha", "sha", .released, try std.fmt.bufPrint(&buf, "note-{d}", .{i}));
    }
    const j = try l.serializeTelemetryJsonAlloc(gpa, 2);
    defer gpa.free(j);
    try std.testing.expect(std.mem.indexOf(u8, j, "\"note-4\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, j, "\"note-3\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, j, "\"note-2\"") == null);
}
