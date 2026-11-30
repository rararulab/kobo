import { CommandPalette } from "@/components/command-palette";
import { ComposerBar } from "@/components/composer-bar";
import { GatesView } from "@/components/gates-view";
import { GatewayView } from "@/components/gateway-view";
import { IncidentsView } from "@/components/incidents-view";
import { LoginGate } from "@/components/login-gate";
import { PipelineView } from "@/components/pipeline-view";
import { ReceiptsView } from "@/components/receipts-view";
import { type ConsoleView, Sidebar } from "@/components/sidebar";
import { TicketInspector } from "@/components/ticket-inspector";
import { Topbar } from "@/components/topbar";
import { Button } from "@/components/ui/button";
import { useTelemetry } from "@/hooks/use-telemetry";
import { useTheme } from "@/hooks/use-theme";
import { filterTickets, resolveTelemetryRuns } from "@kobo/sdk";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";

const VIEW_TITLES: Record<ConsoleView, string> = {
  pipeline: "Active Pipeline",
  gates: "Human Gates",
  gateway: "Agent Gateway",
  incidents: "Incidents & Feed",
  receipts: "Receipts & Logs",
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
  const [selectedNode, setSelectedNode] = useState("");
  const [selectedProject, setSelectedProject] = useState("");
  const [selectedTicketId, setSelectedTicketId] = useState("");
  const [selectedReceipt, setSelectedReceipt] = useState("");
  const [search, setSearch] = useState("");
  const [autoRefresh, setAutoRefresh] = useState(true);
  const [composerOpen, setComposerOpen] = useState(false);
  const [cmdOpen, setCmdOpen] = useState(false);
  const [sidebarOpen, setSidebarOpen] = useState(false);
  const [toastMsg, setToastMsg] = useState("");

  const searchRef = useRef<HTMLInputElement | null>(null);
  const { theme, toggleTheme } = useTheme();
  const { client, auth, nodes, data, loading, error, refresh } = useTelemetry(
    selectedNode,
    autoRefresh,
  );

  const notify = useCallback((msg: string) => {
    setToastMsg(msg);
    window.setTimeout(() => setToastMsg((cur) => (cur === msg ? "" : cur)), 3000);
  }, []);

  useEffect(() => {
    function onKeyDown(e: KeyboardEvent) {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "k") {
        e.preventDefault();
        setCmdOpen((v) => !v);
        return;
      }
      const tag = document.activeElement?.tagName;
      if (tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT") return;
      if (e.key === "1") setView("pipeline");
      else if (e.key === "2") setView("gates");
      else if (e.key === "3") setView("gateway");
      else if (e.key === "4") setView("incidents");
      else if (e.key === "5") setView("receipts");
      else if (e.key.toLowerCase() === "c") {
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
  }, [refresh, toggleTheme]);

  const tickets = data?.ledger.tickets ?? [];
  const projects = data?.ledger.projects ?? [];
  const gates = data?.ledger.gates ?? [];
  const incidents = data?.ledger.incidents ?? [];
  const events = data?.events ?? [];
  const usage = data?.usage ?? [];
  const runs = useMemo(() => (data ? resolveTelemetryRuns(data) : []), [data]);

  const visibleTickets = useMemo(
    () => filterTickets(tickets, selectedProject, search),
    [tickets, selectedProject, search],
  );

  const selectedTicket = useMemo(
    () => tickets.find((t) => t.id === selectedTicketId) ?? null,
    [tickets, selectedTicketId],
  );

  const activeNodeName = data?.node.name ?? (selectedNode || "local");
  const connLabel =
    error && !data ? "Disconnected" : `${activeNodeName} · ${fmtTime(data?.node.timestamp)}`;

  if (!loading && auth && !auth.authenticated) {
    return <LoginGate oauthConfigured={auth.oauth_configured} />;
  }

  return (
    <div className="flex h-screen overflow-hidden bg-background text-foreground">
      <Sidebar
        open={sidebarOpen}
        view={view}
        nodeName={activeNodeName}
        nodes={nodes}
        selectedNode={selectedNode}
        projects={projects}
        selectedProject={selectedProject}
        counts={{
          pipeline: tickets.length,
          gates: gates.filter((g) => g.status === "pending").length,
          usage: usage.length,
          incidents: incidents.filter((i) => i.status !== "resolved").length,
          receipts: runs.length,
        }}
        selfUpgrade={data?.self_upgrade}
        authUser={auth?.user}
        authMode={auth?.mode}
        onSelectView={(v) => {
          setView(v);
          setSidebarOpen(false);
        }}
        onSelectNode={(n) => setSelectedNode(n)}
        onToggleProject={(pid) => setSelectedProject((cur) => (cur === pid ? "" : pid))}
        onOpenComposer={() => setComposerOpen((v) => !v)}
        onOpenCommand={() => setCmdOpen(true)}
      />

      <div className="flex min-w-0 flex-1 flex-col overflow-hidden">
        <Topbar
          title={VIEW_TITLES[view]}
          selectedProject={selectedProject}
          search={search}
          searchInputRef={searchRef}
          connected={!error || Boolean(data)}
          connLabel={connLabel}
          autoRefresh={autoRefresh}
          theme={theme}
          onToggleSidebar={() => setSidebarOpen((v) => !v)}
          onClearProject={() => setSelectedProject("")}
          onSearchChange={setSearch}
          onToggleAutoRefresh={() => setAutoRefresh((v) => !v)}
          onRefresh={() => void refresh()}
          onToggleTheme={toggleTheme}
        />

        {composerOpen ? (
          <ComposerBar
            client={client}
            projects={projects}
            onClose={() => setComposerOpen(false)}
            onSuccess={(msg) => {
              notify(msg);
              void refresh();
            }}
          />
        ) : null}

        <main className="flex-1 overflow-y-auto">
          {loading ? (
            <div className="flex flex-col gap-2 p-4">
              <div className="h-9 rounded bg-card opacity-70" />
              <div className="h-9 rounded bg-card opacity-70" />
              <div className="h-9 rounded bg-card opacity-70" />
            </div>
          ) : error && !data ? (
            <div className="px-6 py-16 text-center">
              <h2 className="mb-1.5 text-sm font-semibold">Unable to reach Kobo telemetry</h2>
              <p className="mx-auto mb-3 max-w-[46ch] text-xs text-muted-foreground">
                {error}. Start <code className="font-mono">kobo serve</code> locally or configure{" "}
                <code className="font-mono">KOBO_TELEMETRY_URL</code> on your worker node.
              </p>
              <Button onClick={() => void refresh()}>Retry connection</Button>
            </div>
          ) : view === "pipeline" ? (
            <PipelineView
              tickets={visibleTickets}
              selectedTicketId={selectedTicketId}
              onSelectTicket={setSelectedTicketId}
            />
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
            <GatewayView gateway={data?.gateway} usage={usage} />
          ) : view === "incidents" ? (
            <IncidentsView
              incidents={incidents}
              events={events}
              selfUpgrade={data?.self_upgrade}
              onSelectTicket={(id) => {
                setSelectedTicketId(id);
              }}
            />
          ) : (
            <ReceiptsView
              runs={runs}
              search={search}
              selectedName={selectedReceipt}
              onSelect={setSelectedReceipt}
              onCopied={() => notify("Copied run log")}
            />
          )}
        </main>
      </div>

      <TicketInspector
        ticket={selectedTicket}
        runs={runs}
        events={events}
        onClose={() => setSelectedTicketId("")}
      />

      <CommandPalette
        open={cmdOpen}
        tickets={tickets}
        onOpenChange={setCmdOpen}
        onSelectView={setView}
        onSelectTicket={setSelectedTicketId}
        onOpenComposer={() => setComposerOpen(true)}
        onRefresh={() => void refresh()}
        onToggleTheme={toggleTheme}
      />

      {toastMsg ? (
        <div
          aria-live="polite"
          className="fixed bottom-4 right-4 z-40 rounded-md border border-border bg-popover px-3 py-2 text-xs text-popover-foreground shadow-lg"
        >
          {toastMsg}
        </div>
      ) : null}
    </div>
  );
}
