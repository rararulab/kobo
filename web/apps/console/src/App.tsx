import { AppRail, type ConsoleView } from "@/components/app-rail";
import { BoardView } from "@/components/board-view";
import { CommandPalette } from "@/components/command-palette";
import { ComposerBar } from "@/components/composer-bar";
import { GatesView } from "@/components/gates-view";
import { GatewayView } from "@/components/gateway-view";
import { IncidentsView } from "@/components/incidents-view";
import { LoginGate } from "@/components/login-gate";
import { PipelineView } from "@/components/pipeline-view";
import { ReceiptsView } from "@/components/receipts-view";
import { SpacePanel } from "@/components/space-panel";
import { TicketDetail } from "@/components/ticket-detail";
import { type IssueLayoutMode, Topbar } from "@/components/topbar";
import { Button } from "@/components/ui/button";
import { useTelemetry } from "@/hooks/use-telemetry";
import { useTheme } from "@/hooks/use-theme";
import { extractRuns, filterTickets, selectAgentAlerts } from "@kobo/sdk";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { AgentHealthBanner } from "./components/agent-health-banner";

const VIEW_TITLES: Record<ConsoleView, string> = {
  pipeline: "Issues",
  gates: "Human Gates",
  gateway: "Agents & Runtimes",
  incidents: "Autopilots & Ops",
  receipts: "Execution Runs",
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
  const [view, setView] = useState<ConsoleView>("pipeline");
  const [layoutMode, setLayoutMode] = useState<IssueLayoutMode>("board");
  const [selectedNode, setSelectedNode] = useState("");
  const [selectedProject, setSelectedProject] = useState("");
  const [selectedTicketId, setSelectedTicketId] = useState("");
  const [selectedReceipt, setSelectedReceipt] = useState("");
  const [search, setSearch] = useState("");
  const [autoRefresh, setAutoRefresh] = useState(true);
  const [composerOpen, setComposerOpen] = useState(false);
  const [cmdOpen, setCmdOpen] = useState(false);
  const [sidebarOpen, setSidebarOpen] = useState(false);
  const [loopTriggering, setLoopTriggering] = useState(false);
  const [toastMsg, setToastMsg] = useState("");

  const searchRef = useRef<HTMLInputElement | null>(null);
  const { theme, toggleTheme } = useTheme();
  const { client, auth, nodes, data, loading, syncing, pollIntervalMs, error, refresh } =
    useTelemetry(selectedNode, autoRefresh);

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
        setSelectedTicketId("");
        setView("pipeline");
      } else if (e.key === "2") {
        setSelectedTicketId("");
        setView("gates");
      } else if (e.key === "3") {
        setSelectedTicketId("");
        setView("gateway");
      } else if (e.key === "4") {
        setSelectedTicketId("");
        setView("incidents");
      } else if (e.key === "5") {
        setSelectedTicketId("");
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
      } else if (e.key === "Escape") {
        setSelectedTicketId("");
      }
    }
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [refresh, selectedTicketId, toggleTheme, view]);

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

  const activeNodeName = data?.node.name ?? (selectedNode || "local-rara");
  const connected = !error || Boolean(data);
  const connLabel =
    error && !data ? "Disconnected" : `${activeNodeName} · ${fmtTime(data?.node.timestamp)}`;

  const pendingGates = gates.filter((g) => g.status === "pending").length;
  const openIncidents = incidents.filter((i) => i.status !== "resolved").length;

  if (!loading && auth && !auth.authenticated) {
    return <LoginGate oauthConfigured={auth.oauth_configured} />;
  }

  return (
    <div className="flex h-screen overflow-hidden bg-app-shell text-foreground">
      <AppRail
        view={view}
        pendingGates={pendingGates}
        openIncidents={openIncidents}
        theme={theme}
        authUser={auth?.user}
        authMode={auth?.mode}
        onSelectView={(v) => {
          setSelectedTicketId("");
          setView(v);
        }}
        onOpenCommand={() => setCmdOpen(true)}
        onToggleTheme={toggleTheme}
      />

      <SpacePanel
        open={sidebarOpen}
        view={view}
        nodeName={activeNodeName}
        nodes={nodes}
        selectedNode={selectedNode}
        projects={projects}
        selectedProject={selectedProject}
        counts={{
          pipeline: tickets.length,
          gates: pendingGates,
          agents: data?.gateway.profiles.length ?? 0,
          incidents: openIncidents,
          runs: runs.length,
        }}
        selfUpgrade={data?.self_upgrade}
        loopTriggering={loopTriggering}
        connected={connected}
        onSelectView={(v) => {
          setSelectedTicketId("");
          setView(v);
          setSidebarOpen(false);
        }}
        onSelectNode={setSelectedNode}
        onToggleProject={(pid) => setSelectedProject((cur) => (cur === pid ? "" : pid))}
        onOpenComposer={() => setComposerOpen((v) => !v)}
        onOpenCommand={() => setCmdOpen(true)}
        onTriggerLoop={() => void handleTriggerLoop()}
      />

      <div className="flex min-w-0 flex-1 flex-col p-1.5 pl-0 lg:p-2 lg:pl-0">
        <div className="flex min-h-0 flex-1 flex-col overflow-hidden rounded-xl border-[0.5px] border-surface-border bg-page-canvas shadow-[var(--surface-shadow)]">
          {selectedTicket ? (
            <TicketDetail
              ticket={selectedTicket}
              runs={runs}
              activeRuns={activeRuns}
              usage={usage}
              events={events}
              loopTriggering={loopTriggering}
              onBack={() => setSelectedTicketId("")}
              onTriggerLoop={() => void handleTriggerLoop()}
              onCopied={() => notify("Copied run output")}
              client={client}
              onNotify={notify}
              lease={leases.find((l) => l.ticket_id === selectedTicket.id)}
            />
          ) : (
            <>
              <Topbar
                title={VIEW_TITLES[view]}
                showLayoutToggle={view === "pipeline"}
                layoutMode={layoutMode}
                selectedProject={selectedProject}
                search={search}
                searchInputRef={searchRef}
                connected={connected}
                connLabel={connLabel}
                autoRefresh={autoRefresh}
                syncing={syncing}
                pollIntervalMs={pollIntervalMs}
                onToggleSidebar={() => setSidebarOpen((v) => !v)}
                onLayoutModeChange={setLayoutMode}
                onClearProject={() => setSelectedProject("")}
                onSearchChange={setSearch}
                onToggleAutoRefresh={() => setAutoRefresh((v) => !v)}
                onRefresh={() => void refresh()}
              />

              {composerOpen ? (
                <ComposerBar
                  client={client}
                  projects={projects}
                  intakeJobs={intakeJobs}
                  onClose={() => setComposerOpen(false)}
                  onSuccess={(msg) => {
                    notify(msg);
                    void refresh();
                  }}
                />
              ) : null}

              {data?.source?.mode === "snapshot" ? (
                <output className="block mx-4 mt-3 rounded-lg border border-[var(--state-warn)] px-3 py-2 text-xs text-[var(--state-warn)]">
                  Read-only: {data.source.reason}. Showing {activeNodeName}'s last pushed snapshot (
                  {fmtTime(data.node.timestamp)}); actions fail until the live API is back.
                </output>
              ) : null}

              <AgentHealthBanner
                alerts={agentAlerts}
                enabledCount={enabledAgents}
                nodeName={activeNodeName}
              />

              <main className="min-h-0 flex-1 overflow-y-auto">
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
                      onSelectTicket={setSelectedTicketId}
                    />
                  ) : (
                    <PipelineView
                      tickets={visibleTickets}
                      usage={usage}
                      selectedTicketId={selectedTicketId}
                      onSelectTicket={setSelectedTicketId}
                    />
                  )
                ) : view === "gates" ? (
                  <GatesView
                    gates={gates}
                    client={client}
                    onResolved={(msg) => {
                      notify(msg);
                      void refresh();
                    }}
                  />
                ) : view === "gateway" ? (
                  <GatewayView
                    node={data?.node}
                    gateway={data?.gateway}
                    selfUpgrade={data?.self_upgrade}
                    usage={usage}
                    loopTriggering={loopTriggering}
                    onTriggerLoop={() => void handleTriggerLoop()}
                  />
                ) : view === "incidents" ? (
                  <IncidentsView
                    incidents={incidents}
                    events={events}
                    selfUpgrade={data?.self_upgrade}
                    loopTriggering={loopTriggering}
                    onSelectTicket={(id) => {
                      setView("pipeline");
                      setSelectedTicketId(id);
                    }}
                    onTriggerLoop={() => void handleTriggerLoop()}
                  />
                ) : (
                  <ReceiptsView
                    runs={runs}
                    search={search}
                    selectedName={selectedReceipt}
                    onSelect={setSelectedReceipt}
                    onSelectTicket={(id) => {
                      setView("pipeline");
                      setSelectedTicketId(id);
                    }}
                    onCopied={() => notify("Copied run output")}
                  />
                )}
              </main>
            </>
          )}
        </div>
      </div>

      <CommandPalette
        open={cmdOpen}
        tickets={tickets}
        onOpenChange={setCmdOpen}
        onSelectView={(v) => {
          setSelectedTicketId("");
          setView(v);
        }}
        onSelectTicket={setSelectedTicketId}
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
