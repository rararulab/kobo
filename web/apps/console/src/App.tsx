import { BoardView } from "@/components/board-view";
import { CommandPalette } from "@/components/command-palette";
import { Composer } from "@/components/composer-bar";
import { GatesView } from "@/components/gates-view";
import { GatewayView } from "@/components/gateway-view";
import { IncidentsView } from "@/components/incidents-view";
import { LoginGate } from "@/components/login-gate";
import { PipelineView } from "@/components/pipeline-view";
import { ReceiptsView } from "@/components/receipts-view";
import { TicketDetail } from "@/components/ticket-detail";
import { type ConsoleView, TopNav } from "@/components/top-nav";
import { type IssueLayoutMode, Topbar } from "@/components/topbar";
import { Button } from "@/components/ui/button";
import { useRoute } from "@/hooks/use-route";
import { useTelemetry } from "@/hooks/use-telemetry";
import { useTheme } from "@/hooks/use-theme";
import { extractRuns, filterTickets, selectAgentAlerts } from "@kobo/sdk";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { AgentHealthBanner } from "./components/agent-health-banner";

const VIEW_LEADS: Record<ConsoleView, string> = {
  pipeline: "Every issue the factory is planning, building, verifying or waiting on you for.",
  gates: "Decisions only a human can make. The factory waits here until you answer.",
  gateway: "The agents Kobo can run, whether each one can run right now, and what they cost.",
  incidents: "Incidents, canary state and the event stream: what the factory did on its own.",
  receipts: "Every agent and verify run, with its output and outcome.",
};

function fmtTime(ts?: number): string {
  if (!ts) return "Live";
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
    (id: string) => navigate({ view: "pipeline", ticketId: id }),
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

  const handleTriggerLoop = useCallback(async () => {
    if (loopTriggering) return;
    setLoopTriggering(true);
    try {
      await client.triggerLoop();
      notify("Autonomous factory loop triggered");
      window.setTimeout(() => void refresh(), 1200);
    } catch (err) {
      notify(`Loop trigger failed: ${err instanceof Error ? err.message : "error"}`);
    } finally {
      setLoopTriggering(false);
    }
  }, [client, loopTriggering, notify, refresh]);

  useEffect(() => {
    function onKeyDown(e: KeyboardEvent) {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "k") {
        e.preventDefault();
        setCmdOpen((v) => !v);
        return;
      }
      const tag = document.activeElement?.tagName;
      if (tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT") return;
      if (e.key === "1") {
        setView("pipeline");
      } else if (e.key === "2") {
        setView("gates");
      } else if (e.key === "3") {
        setView("gateway");
      } else if (e.key === "4") {
        setView("incidents");
      } else if (e.key === "5") {
        setView("receipts");
      } else if (e.key.toLowerCase() === "b" && view === "pipeline" && !selectedTicketId) {
        setLayoutMode("board");
      } else if (e.key.toLowerCase() === "l" && view === "pipeline" && !selectedTicketId) {
        setLayoutMode("list");
      } else if (e.key.toLowerCase() === "c") {
        e.preventDefault();
        setComposerOpen(true);
      } else if (e.key.toLowerCase() === "r") {
        void refresh();
      } else if (e.key.toLowerCase() === "t") {
        toggleTheme();
      } else if (e.key === "/") {
        e.preventDefault();
        searchRef.current?.focus();
      } else if (e.key === "Escape" && !composerOpen && !cmdOpen) {
        navigate({ ticketId: "" });
      }
    }
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [refresh, selectedTicketId, toggleTheme, view, setView, navigate, composerOpen, cmdOpen]);

  const tickets = data?.ledger.tickets ?? [];
  const projects = data?.ledger.projects ?? [];
  const gates = data?.ledger.gates ?? [];
  const incidents = data?.ledger.incidents ?? [];
  const events = data?.events ?? [];
  const usage = data?.usage ?? [];
  const activeRuns = data?.active_runs ?? [];
  const leases = data?.leases ?? [];
  const intakeJobs = data?.intake_jobs ?? [];
  const agentAlerts = useMemo(
    () => (data ? selectAgentAlerts(data.gateway, data.node.timestamp) : []),
    [data],
  );
  const enabledAgents = data?.gateway.profiles.filter((p) => p.enabled).length ?? 0;
  const runs = useMemo(() => extractRuns(data), [data]);

  const visibleTickets = useMemo(
    () => filterTickets(tickets, selectedProject, search),
    [tickets, selectedProject, search],
  );

  const selectedTicket = useMemo(
    () => tickets.find((t) => t.id === selectedTicketId) ?? null,
    [tickets, selectedTicketId],
  );

  const activeNodeName = data?.node.name ?? "local-rara";
  const connected = !error || Boolean(data);
  const connLabel =
    error && !data
      ? "disconnected"
      : [activeNodeName, data?.node.timestamp ? fmtTime(data.node.timestamp) : ""]
          .filter(Boolean)
          .join(" · ");

  const pendingGates = gates.filter((g) => g.status === "pending").length;
  const projectCounts = useMemo(() => {
    const counts: Record<string, number> = {};
    for (const t of tickets) {
      if (t.stage === "live" || t.stage === "rejected") continue;
      counts[t.project_id] = (counts[t.project_id] ?? 0) + 1;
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

  if (!loading && auth && !auth.authenticated) {
    return <LoginGate oauthConfigured={auth.oauth_configured} />;
  }

  return (
    <div className="flex h-screen flex-col overflow-hidden bg-app-shell text-foreground">
      <TopNav
        view={view}
        badges={{ gates: pendingGates, incidents: openIncidents }}
        theme={theme}
        syncing={syncing}
        loopTriggering={loopTriggering}
        authUser={auth?.user}
        authMode={auth?.mode}
        onSelectView={setView}
        onOpenCommand={() => setCmdOpen(true)}
        onOpenComposer={() => setComposerOpen((v) => !v)}
        onTriggerLoop={() => void handleTriggerLoop()}
        onRefresh={() => void refresh()}
        onToggleTheme={toggleTheme}
      />

      <div className="scrollbar-slim min-h-0 flex-1 overflow-y-auto">
        <div className="mx-auto flex min-h-full w-full max-w-[1280px] flex-col">
          {selectedTicket ? (
            <div className="m-2 flex-1 overflow-hidden rounded-2xl border border-surface-border bg-surface shadow-[var(--surface-shadow)] sm:m-4">
              <TicketDetail
                ticket={selectedTicket}
                runs={runs}
                activeRuns={activeRuns}
                usage={usage}
                events={events}
                loopTriggering={loopTriggering}
                onBack={() => navigate({ ticketId: "" })}
                onTriggerLoop={() => void handleTriggerLoop()}
                onCopied={() => notify("Copied run output")}
                client={client}
                onNotify={notify}
                lease={leases.find((l) => l.ticket_id === selectedTicket.id)}
                pendingGate={gates.find(
                  (g) => g.ticket_id === selectedTicket.id && g.status === "pending",
                )}
                onGateResolved={onGateResolved}
              />
            </div>
          ) : (
            <>
              <Topbar
                lead={VIEW_LEADS[view]}
                showLayoutToggle={view === "pipeline"}
                layoutMode={layoutMode}
                projects={projects}
                selectedProject={selectedProject}
                projectCounts={projectCounts}
                search={search}
                searchInputRef={searchRef}
                connected={connected}
                connLabel={connLabel}
                autoRefresh={autoRefresh}
                onLayoutModeChange={setLayoutMode}
                onToggleProject={(pid) =>
                  navigate({ project: pid === selectedProject ? "" : pid, ticketId: "" })
                }
                onSearchChange={setSearch}
                onToggleAutoRefresh={() => setAutoRefresh((v) => !v)}
              />

              {data?.source?.mode === "snapshot" ? (
                <output className="mx-3 mb-6 block rounded-xl border border-surface-border bg-[var(--state-warn-soft)] px-4 py-2.5 text-label text-[var(--state-warn)] sm:mx-6">
                  Read-only: {data.source.reason}. Showing {activeNodeName}'s last pushed snapshot (
                  {fmtTime(data.node.timestamp)}); actions fail until the live API is back.
                </output>
              ) : null}

              {view !== "pipeline" ? null : (
                <AgentHealthBanner
                  alerts={agentAlerts}
                  enabledCount={enabledAgents}
                  nodeName={activeNodeName}
                />
              )}

              <main className="flex-1 px-3 pb-10 sm:px-6">
                {loading ? (
                  <div className="grid grid-cols-1 gap-3 p-4 md:grid-cols-3">
                    <div className="h-64 rounded-xl bg-surface opacity-70" />
                    <div className="h-64 rounded-xl bg-surface opacity-70" />
                    <div className="h-64 rounded-xl bg-surface opacity-70" />
                  </div>
                ) : error && !data ? (
                  <div className="px-6 py-20 text-center">
                    <h2 className="mb-1.5 text-sm font-semibold">Unable to reach Kobo telemetry</h2>
                    <p className="mx-auto mb-4 max-w-[46ch] text-xs text-muted-foreground">
                      {error}. Ensure <code className="font-mono">kobo serve</code> is running on
                      your worker node or check the Cloudflare Tunnel status.
                    </p>
                    <Button onClick={() => void refresh()}>Retry connection</Button>
                  </div>
                ) : view === "pipeline" ? (
                  layoutMode === "board" ? (
                    <BoardView
                      tickets={visibleTickets}
                      usage={usage}
                      runs={runs}
                      activeRuns={activeRuns}
                      selectedTicketId={selectedTicketId}
                      onSelectTicket={openTicket}
                    />
                  ) : (
                    <PipelineView
                      tickets={visibleTickets}
                      usage={usage}
                      selectedTicketId={selectedTicketId}
                      onSelectTicket={openTicket}
                    />
                  )
                ) : view === "gates" ? (
                  <GatesView
                    gates={
                      selectedProject
                        ? gates.filter((g) => g.project_id === selectedProject)
                        : gates
                    }
                    tickets={tickets}
                    client={client}
                    onResolved={onGateResolved}
                    onOpenTicket={openTicket}
                  />
                ) : view === "gateway" ? (
                  <GatewayView gateway={data?.gateway} usage={usage} />
                ) : view === "incidents" ? (
                  <IncidentsView
                    incidents={incidents}
                    events={events}
                    selfUpgrade={data?.self_upgrade}
                    onSelectTicket={openTicket}
                  />
                ) : (
                  <ReceiptsView
                    runs={runs}
                    search={search}
                    selectedName={selectedReceipt}
                    onSelect={setSelectedReceipt}
                    onSelectTicket={openTicket}
                    onCopied={() => notify("Copied run output")}
                  />
                )}
              </main>
            </>
          )}
        </div>
      </div>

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
        />
      ) : null}

      <CommandPalette
        open={cmdOpen}
        tickets={tickets}
        onOpenChange={setCmdOpen}
        onSelectView={setView}
        onSelectTicket={openTicket}
        onOpenComposer={() => setComposerOpen(true)}
        onTriggerLoop={() => void handleTriggerLoop()}
        onRefresh={() => void refresh()}
        onToggleTheme={toggleTheme}
      />

      {toastMsg ? (
        <div
          aria-live="polite"
          className="fixed bottom-4 right-4 z-40 rounded-lg border border-surface-border bg-popover px-3.5 py-2 text-xs font-medium text-popover-foreground shadow-lg"
        >
          {toastMsg}
        </div>
      ) : null}
    </div>
  );
}
