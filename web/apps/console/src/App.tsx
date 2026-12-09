import { useRoute } from "@/hooks/use-route";
import { useTelemetry } from "@/hooks/use-telemetry";
import { useTheme } from "@/hooks/use-theme";
import { eventMatches, gateMatches } from "@/lib/console";
import { streetCounts } from "@/lib/overview";
import { cn } from "@/lib/utils";
import { AgentsPage } from "@/pages/agents/agents-page";
import { InboxPage } from "@/pages/inbox";
import { AgentHealthBanner } from "@/pages/issues/agent-health-banner";
import { IssuesPage } from "@/pages/issues/issues-page";
import { TicketPage } from "@/pages/issues/ticket-page";
import { OpsPage } from "@/pages/ops";
import { OverviewPage } from "@/pages/overview";
import { ProjectsPage } from "@/pages/projects/projects-page";
import { RunsPage } from "@/pages/runs";
import { SignInPage } from "@/pages/sign-in";
import { SpendPage } from "@/pages/spend";
import { CommandPalette } from "@/shell/command-palette";
import { Composer } from "@/shell/composer";
import { type IssueLayoutMode, PageHead } from "@/shell/page-head";
import { PageError, PageLoading } from "@/shell/page-states";
import { type ConsoleView, TopNav, VIEW_TABS } from "@/shell/top-nav";
import { useShortcuts } from "@/shell/use-shortcuts";
import { extractRuns, filterTickets, selectAgentAlerts, selectAgentCounts } from "@kobo/sdk";
import { Plus } from "lucide-react";
import { type ReactNode, useCallback, useMemo, useRef, useState } from "react";

const VIEW_LEADS: Record<ConsoleView, string> = {
  overview: "",
  issues: "工厂正在规划、开发、验证或等你处理的所有工单。",
  inbox: "只有你能做的决定。你回复之前，工厂会一直在这里等。",
  projects: "每个项目的进度、花费和最近一次发布。点开看它的需求。",
  spend: "智能体花了多少钱：按天、按项目、按智能体。",
  agents: "Kobo 可调用的智能体：每个现在能不能跑，各花了多少钱。",
  ops: "事故、金丝雀状态和事件流：工厂自己做了些什么。",
  runs: "每一次智能体运行和验证运行，以及输出和结果。",
};

function fmtTime(ts?: number): string {
  if (!ts) return "实时";
  return new Date(ts * 1000).toLocaleTimeString([], {
    hour12: false,
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
  });
}

export function App() {
  const { route, navigate } = useRoute();
  const { view, ticketId: selectedTicketId, project: selectedProject } = route;
  const setView = useCallback((v: ConsoleView) => navigate({ view: v, ticketId: "" }), [navigate]);
  const openTicket = useCallback(
    (id: string) => navigate({ view: "issues", ticketId: id }),
    [navigate],
  );
  const [layoutMode, setLayoutMode] = useState<IssueLayoutMode>("list");
  const [selectedReceipt, setSelectedReceipt] = useState("");
  const [search, setSearch] = useState("");
  const [autoRefresh, setAutoRefresh] = useState(true);
  const [composerOpen, setComposerOpen] = useState(false);
  const [cmdOpen, setCmdOpen] = useState(false);
  const [loopTriggering, setLoopTriggering] = useState(false);
  const [toastMsg, setToastMsg] = useState("");

  const searchRef = useRef<HTMLInputElement | null>(null);
  const { theme, toggleTheme } = useTheme();
  const { client, auth, data, loading, syncing, error, refresh } = useTelemetry("", autoRefresh);

  const notify = useCallback((msg: string) => {
    setToastMsg(msg);
    window.setTimeout(() => setToastMsg((cur) => (cur === msg ? "" : cur)), 3200);
  }, []);

  // A request needs a project: with none, the overview shows how to add one.
  const noProjects = data !== null && data.ledger.projects.length === 0;
  const openComposer = useCallback(() => {
    if (!noProjects) return setComposerOpen(true);
    setView("overview");
    notify("先添加一个项目，才能提新需求");
  }, [noProjects, notify, setView]);

  const handleTriggerLoop = useCallback(async () => {
    if (loopTriggering) return;
    setLoopTriggering(true);
    try {
      await client.triggerLoop();
      notify("已触发工厂循环");
      window.setTimeout(() => void refresh(), 1200);
    } catch (err) {
      notify(`触发循环失败：${err instanceof Error ? err.message : "未知错误"}`);
    } finally {
      setLoopTriggering(false);
    }
  }, [client, loopTriggering, notify, refresh]);

  const onIssueList = view === "issues" && !selectedTicketId;
  useShortcuts({
    "0": () => setView("overview"),
    "1": () => setView("issues"),
    "2": () => setView("inbox"),
    "3": () => setView("agents"),
    "4": () => setView("ops"),
    "5": () => setView("runs"),
    b: () => onIssueList && setLayoutMode("board"),
    l: () => onIssueList && setLayoutMode("list"),
    c: openComposer,
    r: () => void refresh(),
    t: toggleTheme,
    "/": () => searchRef.current?.focus(),
    escape: () => !composerOpen && !cmdOpen && navigate({ ticketId: "" }),
    "mod+k": () => setCmdOpen((v) => !v),
  });

  const tickets = data?.ledger.tickets ?? [];
  const projects = data?.ledger.projects ?? [];
  const gates = data?.ledger.gates ?? [];
  const incidents = data?.ledger.incidents ?? [];
  const events = data?.events ?? [];
  const usage = data?.usage ?? [];
  const activeRuns = data?.active_runs ?? [];
  const leases = data?.leases ?? [];
  const intakeJobs = data?.intake_jobs ?? [];
  const visibleIntake = intakeJobs
    .filter((j) => !selectedProject || j.project_id === selectedProject)
    .slice(0, 5);
  const agentAlerts = useMemo(
    () => (data ? selectAgentAlerts(data.gateway, data.node.timestamp, data.agent_connect) : []),
    [data],
  );
  const agentCounts = useMemo(
    () =>
      data
        ? selectAgentCounts(data.gateway, data.agent_connect, data.node.timestamp)
        : { enabled: 0, connected: 0, available: 0 },
    [data],
  );
  const enabledAgents = agentCounts.enabled;
  const planning = intakeJobs.filter((j) => j.status === "pending" || j.status === "running");
  const street = streetCounts(tickets, planning.length, agentCounts);
  const runs = useMemo(() => extractRuns(data), [data]);

  const visibleTickets = useMemo(
    () => filterTickets(tickets, selectedProject, search),
    [tickets, selectedProject, search],
  );

  // Under `#/projects` the second path segment is a project id, not a ticket.
  const selectedTicket = useMemo(
    () => (view === "projects" ? null : (tickets.find((t) => t.id === selectedTicketId) ?? null)),
    [tickets, selectedTicketId, view],
  );

  const activeNodeName = data?.node.name ?? "local-rara";
  const connected = !error || Boolean(data);
  const connLabel =
    error && !data
      ? "已断开"
      : [activeNodeName, data?.node.timestamp ? fmtTime(data.node.timestamp) : ""]
          .filter(Boolean)
          .join(" · ");

  const pendingGates = gates.filter((g) => g.status === "pending").length;
  const projectCounts = useMemo(() => {
    const counts: Record<string, { active: number; total: number }> = {};
    for (const t of tickets) {
      const c = counts[t.project_id] ?? { active: 0, total: 0 };
      c.total += 1;
      if (t.stage !== "live" && t.stage !== "cancelled" && t.stage !== "failed") c.active += 1;
      counts[t.project_id] = c;
    }
    return counts;
  }, [tickets]);
  const onGateResolved = useCallback(
    (msg: string) => {
      notify(msg);
      void refresh();
    },
    [notify, refresh],
  );
  const openIncidents = incidents.filter((i) => i.status !== "resolved").length;

  // Visitors must not see the console's frame flash by before the sign-in page.
  if (!auth) return <div className="min-h-dvh bg-app-shell" />;
  if (!loading && !auth.authenticated) {
    return <SignInPage oauthConfigured={auth.oauth_configured} />;
  }

  const pages: Record<ConsoleView, () => ReactNode> = {
    overview: () => (
      <OverviewPage
        projects={projects}
        tickets={tickets}
        gates={gates}
        releases={data?.ledger.releases ?? []}
        intakeJobs={intakeJobs}
        requirements={data?.requirements}
        inCluster={data?.agent_connect?.in_cluster ?? false}
        agents={agentCounts}
        streetCounts={street}
        activeRuns={activeRuns}
        events={events}
        onOpenTicket={openTicket}
        nowSec={data?.node.timestamp ?? Math.floor(Date.now() / 1000)}
        onOpenProject={(id) => navigate({ view: "projects", ticketId: id })}
        onOpenInbox={(pid) => navigate({ view: "inbox", ticketId: "", project: pid })}
        onOpenAgents={() => setView("agents")}
      />
    ),
    projects: () => (
      <ProjectsPage
        projects={projects}
        tickets={tickets}
        gates={gates}
        releases={data?.ledger.releases ?? []}
        intakeJobs={intakeJobs}
        requirements={data?.requirements}
        inCluster={data?.agent_connect?.in_cluster ?? false}
        events={events}
        activeRuns={activeRuns}
        projectCounts={projectCounts}
        projectId={selectedTicketId}
        client={client}
        onOpenProject={(id) => navigate({ view: "projects", ticketId: id })}
        onOpenTicket={openTicket}
        onResolved={onGateResolved}
      />
    ),
    agents: () => (
      <AgentsPage
        gateway={data?.gateway}
        connect={data?.agent_connect}
        usage={usage}
        client={client}
        onChanged={() => void refresh()}
      />
    ),
    inbox: () => (
      <InboxPage
        gates={gates.filter(
          (g) =>
            (!selectedProject || g.project_id === selectedProject) &&
            gateMatches(
              g,
              tickets.find((t) => t.id === g.ticket_id),
              search,
            ),
        )}
        tickets={tickets}
        projects={projects}
        client={client}
        onResolved={onGateResolved}
        onOpenTicket={openTicket}
      />
    ),
    spend: () => <SpendPage client={client} projects={projects} />,
    ops: () => (
      <OpsPage
        incidents={incidents.filter(
          (i) =>
            (!selectedProject || i.project_id === selectedProject) &&
            `${i.id} ${i.summary} ${i.linked_ticket_id}`
              .toLowerCase()
              .includes(search.trim().toLowerCase()),
        )}
        events={events.filter((ev) => eventMatches(ev, selectedProject, search))}
        tickets={tickets}
        selfUpgrade={data?.self_upgrade}
        onSelectTicket={openTicket}
      />
    ),
    issues: () => (
      <IssuesPage
        layoutMode={layoutMode}
        tickets={visibleTickets}
        projects={projects}
        intakeJobs={visibleIntake}
        usage={usage}
        runs={runs}
        activeRuns={activeRuns}
        selectedTicketId={selectedTicketId}
        onOpenTicket={openTicket}
      />
    ),
    runs: () => (
      <RunsPage
        runs={runs}
        activeRuns={activeRuns}
        tickets={data?.ledger.tickets ?? []}
        client={client}
        search={search}
        selectedName={selectedReceipt}
        onSelect={setSelectedReceipt}
        onSelectTicket={openTicket}
      />
    ),
  };

  return (
    <div className="flex h-dvh flex-col overflow-hidden bg-app-shell text-foreground">
      <TopNav
        view={view}
        badges={{ inbox: pendingGates, ops: openIncidents }}
        theme={theme}
        syncing={syncing}
        connected={connected}
        connLabel={connLabel}
        autoRefresh={autoRefresh}
        onToggleAutoRefresh={() => setAutoRefresh((v) => !v)}
        loopTriggering={loopTriggering}
        authUser={auth.user}
        authMode={auth.mode}
        onSelectView={setView}
        onOpenCommand={() => setCmdOpen(true)}
        onOpenComposer={openComposer}
        onTriggerLoop={() => void handleTriggerLoop()}
        onRefresh={() => void refresh()}
        onToggleTheme={toggleTheme}
      />

      <main className="night-scroll scrollbar-slim min-h-0 flex-1 overflow-y-auto">
        <div className="mx-auto flex min-h-full w-full max-w-[1200px] flex-col">
          {selectedTicket ? (
            <div className="m-2 flex-1 overflow-hidden rounded-2xl border border-surface-border bg-surface shadow-[var(--surface-shadow)] sm:m-4">
              <TicketPage
                ticket={selectedTicket}
                runs={runs}
                activeRuns={activeRuns}
                usage={usage}
                events={events}
                loopTriggering={loopTriggering}
                onBack={() => navigate({ ticketId: "" })}
                onTriggerLoop={() => void handleTriggerLoop()}
                client={client}
                onNotify={notify}
                project={projects.find((p) => p.id === selectedTicket.project_id)}
                lease={leases.find((l) => l.ticket_id === selectedTicket.id)}
                pendingGate={gates.find(
                  (g) => g.ticket_id === selectedTicket.id && g.status === "pending",
                )}
                onGateResolved={onGateResolved}
                onChanged={onGateResolved}
              />
            </div>
          ) : (
            <>
              {/* The overview and a project's page open with their own heading. */}
              {view === "overview" || (view === "projects" && selectedTicketId) ? null : (
                <PageHead
                  title={VIEW_TABS.find((t) => t.id === view)?.label ?? ""}
                  lead={VIEW_LEADS[view]}
                  streetCounts={street}
                  showLayoutToggle={view === "issues"}
                  // Agents are shared across projects and have nothing to search.
                  showFilters={!["overview", "agents", "projects", "spend"].includes(view)}
                  layoutMode={layoutMode}
                  projects={projects}
                  selectedProject={selectedProject}
                  projectCounts={projectCounts}
                  search={search}
                  searchInputRef={searchRef}
                  onLayoutModeChange={setLayoutMode}
                  onToggleProject={(pid) =>
                    navigate({ project: pid === selectedProject ? "" : pid, ticketId: "" })
                  }
                  onSearchChange={setSearch}
                />
              )}

              {data?.source?.mode === "snapshot" ? (
                <output className="mx-3 mb-6 block rounded-xl border border-surface-border bg-[var(--state-warn-soft)] px-4 py-2.5 text-label text-[var(--state-warn)] sm:mx-6">
                  只读：{data.source.reason}。当前显示 {activeNodeName} 最近一次推送的快照（
                  {fmtTime(data.node.timestamp)}），在线 API 恢复前，所有操作都会失败。
                </output>
              ) : null}

              {view !== "issues" ? null : (
                <AgentHealthBanner
                  alerts={agentAlerts}
                  enabledCount={enabledAgents}
                  nodeName={activeNodeName}
                />
              )}

              <div
                className={cn(
                  "flex-1 px-3 pb-24 sm:px-6 md:pb-10",
                  view === "projects" && selectedTicketId && "pt-8",
                )}
              >
                {loading ? (
                  <PageLoading />
                ) : error && !data ? (
                  <PageError error={error} onRetry={() => void refresh()} />
                ) : (
                  pages[view]()
                )}
              </div>
            </>
          )}
        </div>
      </main>

      {projects.length > 0 ? (
        <Composer
          open={composerOpen}
          client={client}
          projects={projects}
          intakeJobs={intakeJobs}
          defaultProject={selectedProject}
          onOpenChange={setComposerOpen}
          onSuccess={(msg) => {
            notify(msg);
            void refresh();
          }}
          onOpenTicket={openTicket}
        />
      ) : null}

      <CommandPalette
        open={cmdOpen}
        tickets={tickets}
        onOpenChange={setCmdOpen}
        onSelectView={setView}
        onSelectTicket={openTicket}
        onOpenComposer={openComposer}
        onTriggerLoop={() => void handleTriggerLoop()}
        onRefresh={() => void refresh()}
        onToggleTheme={toggleTheme}
      />

      {projects.length > 0 ? (
        <button
          type="button"
          onClick={() => setComposerOpen(true)}
          aria-label="新需求"
          className="fixed bottom-5 right-5 z-30 grid h-12 w-12 cursor-pointer place-items-center rounded-full bg-primary text-primary-foreground shadow-lg active:scale-95 md:hidden"
        >
          <Plus className="h-5 w-5" />
        </button>
      ) : null}

      {toastMsg ? (
        <div
          aria-live="polite"
          className="fixed bottom-20 right-4 md:bottom-4 z-40 rounded-lg border border-surface-border bg-popover px-3.5 py-2 text-caption font-medium text-popover-foreground shadow-lg"
        >
          {toastMsg}
        </div>
      ) : null}
    </div>
  );
}
