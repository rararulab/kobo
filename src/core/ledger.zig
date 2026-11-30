const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const limits = @import("limits.zig");
const model = @import("model.zig");

pub const Ledger = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    io: Io,
    state_dir: []const u8,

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

    pub fn init(gpa: Allocator, io: Io, state_dir: []const u8) !Ledger {
        var self: Ledger = .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .io = io,
            .state_dir = try gpa.dupe(u8, state_dir),
        };
        errdefer self.deinit();

        try Io.Dir.cwd().createDirPath(io, state_dir);
        const runs_dir = try std.fmt.allocPrint(gpa, "{s}/runs", .{state_dir});
        defer gpa.free(runs_dir);
        try Io.Dir.cwd().createDirPath(io, runs_dir);

        try self.loadIfExists();
        return self;
    }

    pub fn deinit(self: *Ledger) void {
        self.projects.deinit(self.gpa);
        self.tickets.deinit(self.gpa);
        self.research.deinit(self.gpa);
        self.knowledge.deinit(self.gpa);
        self.releases.deinit(self.gpa);
        self.incidents.deinit(self.gpa);
        self.gates.deinit(self.gpa);
        self.arena.deinit();
        self.gpa.free(self.state_dir);
    }

    pub fn nowUnix(self: *const Ledger) i64 {
        const ts = Io.Timestamp.now(self.io, .real);
        return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
    }

    pub fn dupeStr(self: *Ledger, s: []const u8) ![]const u8 {
        return self.arena.allocator().dupe(u8, s);
    }

    pub fn fmtStr(self: *Ledger, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), fmt, args);
    }

    fn stateFilePath(self: *const Ledger) ![]u8 {
        return std.fmt.allocPrint(self.gpa, "{s}/ledger.state.json", .{self.state_dir});
    }

    fn eventsFilePath(self: *const Ledger) ![]u8 {
        return std.fmt.allocPrint(self.gpa, "{s}/ledger.events.jsonl", .{self.state_dir});
    }

    pub fn loadIfExists(self: *Ledger) !void {
        const path = try self.stateFilePath();
        defer self.gpa.free(path);

        var file = Io.Dir.cwd().openFile(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer file.close(self.io);

        const stat = try file.stat(self.io);
        if (stat.size == 0) return;

        const buf = try self.gpa.alloc(u8, @intCast(stat.size));
        defer self.gpa.free(buf);
        const n = try file.readPositionalAll(self.io, buf, 0);

        const snap = try std.json.parseFromSliceLeaky(
            model.LedgerSnapshot,
            self.arena.allocator(),
            buf[0..n],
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

    pub fn save(self: *const Ledger) !void {
        const path = try self.stateFilePath();
        defer self.gpa.free(path);

        var out: Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();

        try std.json.Stringify.value(self.snapshot(), .{ .whitespace = .indent_2 }, &out.writer);
        try out.writer.writeByte('\n');

        var atomic = try Io.Dir.cwd().createFileAtomic(self.io, path, .{
            .make_path = true,
            .replace = true,
        });
        defer atomic.deinit(self.io);
        try atomic.file.writeStreamingAll(self.io, out.written());
        try atomic.replace(self.io);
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
            .timestamp = self.nowUnix(),
            .kind = kind,
            .actor = actor,
            .project_id = project_id,
            .entity_id = entity_id,
            .message = message,
        };
        self.next_seq += 1;

        var out: Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        try std.json.Stringify.value(ev, .{}, &out.writer);
        try out.writer.writeByte('\n');

        const path = try self.eventsFilePath();
        defer self.gpa.free(path);

        var file = try Io.Dir.cwd().createFile(self.io, path, .{ .truncate = false });
        defer file.close(self.io);
        const end = try file.length(self.io);
        try file.writePositionalAll(self.io, out.written(), end);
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
        if (self.findProject(input.id)) |existing| {
            existing.name = try self.dupeStr(input.name);
            existing.repo_path = try self.dupeStr(input.repo_path);
            existing.cloud_target = try self.dupeStr(input.cloud_target);
            existing.budget_cents = input.budget_cents;
            existing.verify_cmd = try self.dupeStr(input.verify_cmd);
            existing.holdout_cmd = try self.dupeStr(input.holdout_cmd);
            existing.gitops_deploy_cmd = try self.dupeStr(input.gitops_deploy_cmd);
            existing.gitops_rollback_cmd = try self.dupeStr(input.gitops_rollback_cmd);
            existing.blueprint = input.blueprint;
            try self.appendEvent("project.updated", "system", existing.id, existing.id, existing.name);
            try self.save();
            return existing;
        }

        const p: model.Project = .{
            .id = try self.dupeStr(input.id),
            .name = try self.dupeStr(input.name),
            .repo_path = try self.dupeStr(input.repo_path),
            .cloud_target = try self.dupeStr(input.cloud_target),
            .budget_cents = input.budget_cents,
            .spent_cents = input.spent_cents,
            .active_sha = try self.dupeStr(input.active_sha),
            .previous_good_sha = try self.dupeStr(input.previous_good_sha),
            .verify_cmd = try self.dupeStr(input.verify_cmd),
            .holdout_cmd = try self.dupeStr(input.holdout_cmd),
            .gitops_deploy_cmd = try self.dupeStr(input.gitops_deploy_cmd),
            .gitops_rollback_cmd = try self.dupeStr(input.gitops_rollback_cmd),
            .blueprint = input.blueprint,
            .created_at = self.nowUnix(),
        };
        limits.assert(self.projects.items.len < limits.max_projects);
        try self.projects.append(self.gpa, p);
        try self.appendEvent("project.registered", "system", p.id, p.id, p.name);
        try self.save();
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
        limits.assert(project_id.len > 0);
        limits.assert(title.len > 0);
        limits.assert(self.tickets.items.len < limits.max_tickets);
        const proj = self.findProjectConst(project_id) orelse return error.ProjectNotFound;
        const id = try self.fmtStr("{s}-T{d}", .{ proj.id, self.next_ticket_num });
        self.next_ticket_num += 1;

        const now = self.nowUnix();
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
        try self.save();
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
            .created_at = self.nowUnix(),
        };
        try self.research.append(self.gpa, rec);
        try self.appendEvent("research.recorded", "researcher", rec.project_id, rec.id, rec.decision);
        try self.save();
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
            .created_at = self.nowUnix(),
        };
        try self.knowledge.append(self.gpa, entry);
        try self.appendEvent("knowledge.recorded", "archivist", entry.project_id, entry.id, entry.title);
        try self.save();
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
            .created_at = self.nowUnix(),
        };
        try self.releases.append(self.gpa, r);
        try self.appendEvent("release.recorded", "gitops", r.project_id, r.release_id, r.note);
        try self.save();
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
            .created_at = self.nowUnix(),
        };
        try self.gates.append(self.gpa, g);

        if (self.findTicket(ticket_id)) |t| {
            t.stage = .waiting_human;
            t.next_step = try self.fmtStr("Waiting on Human Gate {s} ({s})", .{ id, @tagName(category) });
            t.updated_at = self.nowUnix();
        }

        try self.appendEvent("human_gate.opened", "orchestrator", g.project_id, g.id, g.prompt);
        try self.save();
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
        gate.resolved_at = self.nowUnix();

        if (approve and extra_budget_cents > 0) {
            if (self.findProject(gate.project_id)) |p| {
                p.budget_cents += extra_budget_cents;
            }
            if (self.findTicket(gate.ticket_id)) |t| {
                t.budget_cents += extra_budget_cents;
            }
        }

        if (self.findTicket(gate.ticket_id)) |t| {
            if (approve) {
                t.stage = .implementing;
                t.research_rounds = 0;
                t.verify_retries = 0;
                t.next_step = try self.fmtStr("Human Gate {s} approved: {s}", .{ gate.id, note });
            } else {
                t.stage = .cancelled;
                t.next_step = try self.fmtStr("Human Gate {s} rejected: {s}", .{ gate.id, note });
            }
            t.updated_at = self.nowUnix();
        }

        try self.appendEvent(
            if (approve) "human_gate.approved" else "human_gate.rejected",
            "founder",
            gate.project_id,
            gate.id,
            note,
        );
        try self.save();
        return gate;
    }

    pub fn chargeCost(self: *Ledger, project_id: []const u8, ticket_id: []const u8, cost_cents: u64) !bool {
        var exceeded = false;
        if (self.findProject(project_id)) |p| {
            p.spent_cents += cost_cents;
            if (p.spent_cents > p.budget_cents) exceeded = true;
        }
        if (self.findTicket(ticket_id)) |t| {
            t.spent_cents += cost_cents;
            t.updated_at = self.nowUnix();
            if (t.spent_cents > t.budget_cents) exceeded = true;
        }
        return exceeded;
    }

    pub fn serializeJsonAlloc(self: *const Ledger, gpa: Allocator) ![]u8 {
        var out: Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try std.json.Stringify.value(self.snapshot(), .{ .whitespace = .indent_2 }, &out.writer);
        return out.toOwnedSlice();
    }
};

test "ledger persistence roundtrip and human gate" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tmp_dir = ".factory/test-ledger-roundtrip";

    // Clean any leftover test dir
    Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    {
        var ledger = try Ledger.init(gpa, io, tmp_dir);
        defer ledger.deinit();

        _ = try ledger.registerProject(.{
            .id = "META",
            .name = "Meta Factory",
            .repo_path = ".",
            .budget_cents = 1000,
        });
        const t = try ledger.createTicket("META", "Bootstrap core", "Build self-bootstrap", .bootstrap, 1, 200);
        try std.testing.expectEqualStrings("META-T1", t.id);

        const g = try ledger.openHumanGate("META", t.id, .billing_budget, "Approve cloud budget");
        try std.testing.expectEqualStrings("GATE-1", g.id);
        try std.testing.expectEqual(model.Stage.waiting_human, ledger.findTicket("META-T1").?.stage);

        _ = try ledger.resolveHumanGate("GATE-1", true, "Approved +500c", 500);
        try std.testing.expectEqual(model.Stage.implementing, ledger.findTicket("META-T1").?.stage);
        try std.testing.expectEqual(@as(u64, 700), ledger.findTicket("META-T1").?.budget_cents);
    }

    // Reload from disk and verify durability
    {
        var reloaded = try Ledger.init(gpa, io, tmp_dir);
        defer reloaded.deinit();

        try std.testing.expectEqual(@as(usize, 1), reloaded.projects.items.len);
        try std.testing.expectEqual(@as(usize, 1), reloaded.tickets.items.len);
        try std.testing.expectEqualStrings("META-T1", reloaded.tickets.items[0].id);
        try std.testing.expectEqual(model.Stage.implementing, reloaded.tickets.items[0].stage);
        try std.testing.expectEqual(model.GateStatus.approved, reloaded.gates.items[0].status);
    }
}
