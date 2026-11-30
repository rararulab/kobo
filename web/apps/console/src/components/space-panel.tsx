import type { ConsoleView } from "@/components/app-rail";
import { cn } from "@/lib/utils";
import type { NodeSummary, Project, SelfUpgradeState } from "@kobo/sdk";
import { shortSha } from "@kobo/sdk";
import {
  Activity,
  Bot,
  Cpu,
  FolderGit2,
  Inbox,
  Layers,
  Loader2,
  Play,
  Plus,
  Search,
  Terminal,
} from "lucide-react";

interface SpacePanelProps {
  open: boolean;
  view: ConsoleView;
  nodeName: string;
  nodes: NodeSummary[];
  selectedNode: string;
  projects: Project[];
  selectedProject: string;
  counts: {
    pipeline: number;
    gates: number;
    agents: number;
    incidents: number;
    runs: number;
  };
  selfUpgrade?: SelfUpgradeState;
  loopTriggering: boolean;
  connected: boolean;
  onSelectView: (v: ConsoleView) => void;
  onSelectNode: (node: string) => void;
  onToggleProject: (projectId: string) => void;
  onOpenComposer: () => void;
  onOpenCommand: () => void;
  onTriggerLoop: () => void;
}

const VIEW_LINKS: { id: ConsoleView; label: string; icon: typeof Layers }[] = [
  { id: "pipeline", label: "Issues", icon: Layers },
  { id: "gates", label: "Inbox", icon: Inbox },
  { id: "gateway", label: "Agents & Runtimes", icon: Bot },
  { id: "incidents", label: "Autopilots", icon: Activity },
  { id: "receipts", label: "Runs", icon: Terminal },
];

export function SpacePanel({
  open,
  view,
  nodeName,
  nodes,
  selectedNode,
  projects,
  selectedProject,
  counts,
  selfUpgrade,
  loopTriggering,
  connected,
  onSelectView,
  onSelectNode,
  onToggleProject,
  onOpenComposer,
  onOpenCommand,
  onTriggerLoop,
}: SpacePanelProps) {
  const countMap: Record<ConsoleView, number> = {
    pipeline: counts.pipeline,
    gates: counts.gates,
    gateway: counts.agents,
    incidents: counts.incidents,
    receipts: counts.runs,
  };

  const displayNodes: string[] =
    nodes.length > 0 ? nodes.map((n) => n.name) : [nodeName || "local-rara"];

  return (
    <aside
      aria-label="Workspace navigation"
      className={cn(
        "flex w-[224px] shrink-0 flex-col bg-app-shell px-2.5 py-3 select-none",
        "max-lg:fixed max-lg:bottom-0 max-lg:left-[52px] max-lg:top-0 max-lg:z-30 max-lg:border-r max-lg:border-surface-border max-lg:shadow-[var(--floating-shadow)]",
        !open && "max-lg:hidden",
      )}
    >
      <div className="mb-3 flex items-center justify-between px-2">
        <div className="min-w-0">
          <div className="truncate text-body font-semibold tracking-tight text-foreground">
            Kobo
          </div>
          <div className="truncate text-micro text-faint-foreground">rararulab/kobo</div>
        </div>
        <button
          type="button"
          onClick={onOpenCommand}
          title="Command Palette (⌘K)"
          className="inline-flex h-7 cursor-pointer items-center gap-1 rounded-md px-1.5 font-mono text-micro text-muted-foreground transition-colors duration-150 hover:bg-surface-hover/70 hover:text-foreground"
        >
          <Search className="h-3.5 w-3.5" />
          <span>⌘K</span>
        </button>
      </div>

      <div className="mb-4 flex items-center gap-1.5 px-0.5">
        <button
          type="button"
          onClick={onOpenComposer}
          className="inline-flex h-8 flex-1 cursor-pointer items-center justify-center gap-1.5 rounded-lg bg-surface text-label font-medium text-foreground shadow-[var(--surface-shadow)] ring-[0.5px] ring-inset ring-surface-border transition-[background-color,transform] duration-150 ease-[cubic-bezier(0.23,1,0.32,1)] hover:bg-surface-hover active:scale-[0.97]"
        >
          <Plus className="h-3.5 w-3.5" />
          New Issue
        </button>
        <button
          type="button"
          disabled={loopTriggering}
          onClick={onTriggerLoop}
          title="Trigger autonomous loop now"
          aria-label="Trigger autonomous loop now"
          className="inline-flex h-8 w-8 shrink-0 cursor-pointer items-center justify-center rounded-lg bg-surface text-muted-foreground shadow-[var(--surface-shadow)] ring-[0.5px] ring-inset ring-surface-border transition-[background-color,color,transform] duration-150 ease-[cubic-bezier(0.23,1,0.32,1)] hover:bg-surface-hover hover:text-foreground active:scale-[0.96] disabled:opacity-45"
        >
          {loopTriggering ? (
            <Loader2 className="h-3.5 w-3.5 animate-spin text-foreground" />
          ) : (
            <Play className="h-3.5 w-3.5 translate-x-[0.5px] text-[var(--state-live)]" />
          )}
        </button>
      </div>

      <div className="scrollbar-slim flex flex-1 flex-col gap-5 overflow-y-auto pr-0.5">
        <div className="flex flex-col gap-0.5">
          {VIEW_LINKS.map((item) => {
            const Icon = item.icon;
            const active = view === item.id;
            const cnt = countMap[item.id];
            return (
              <button
                key={item.id}
                type="button"
                onClick={() => onSelectView(item.id)}
                className={cn(
                  "flex h-8 w-full cursor-pointer items-center gap-2.5 rounded-md px-2 text-left text-label transition-colors duration-150",
                  active
                    ? "bg-surface-selected font-medium text-foreground"
                    : "text-muted-foreground hover:bg-surface-hover/70 hover:text-foreground",
                )}
              >
                <Icon className="h-4 w-4 shrink-0 stroke-[1.75] opacity-80" />
                <span className="truncate">{item.label}</span>
                {cnt > 0 ? (
                  <span
                    className={cn(
                      "ml-auto rounded-full px-1.5 py-0.5 font-mono text-micro tabular-nums",
                      item.id === "gates"
                        ? "bg-[var(--state-warn-soft)] text-[var(--state-warn)]"
                        : item.id === "incidents"
                          ? "bg-[var(--state-danger-soft)] text-[var(--state-danger)]"
                          : "text-faint-foreground",
                    )}
                  >
                    {cnt}
                  </span>
                ) : null}
              </button>
            );
          })}
        </div>

        <div>
          <div className="mb-1.5 flex items-center justify-between px-2">
            <span className="text-micro font-medium text-faint-foreground">Projects</span>
            {selectedProject ? (
              <button
                type="button"
                onClick={() => onToggleProject(selectedProject)}
                className="cursor-pointer text-micro text-muted-foreground hover:text-foreground"
              >
                Clear
              </button>
            ) : null}
          </div>
          <div className="flex flex-col gap-0.5">
            {projects.length === 0 ? (
              <div className="px-2 py-1 text-caption text-faint-foreground">No projects</div>
            ) : (
              projects.map((p) => {
                const active = selectedProject === p.id;
                const pct =
                  p.budget_cents > 0
                    ? Math.min(100, Math.round((p.spent_cents / p.budget_cents) * 100))
                    : 0;
                return (
                  <button
                    key={p.id}
                    type="button"
                    onClick={() => onToggleProject(p.id)}
                    className={cn(
                      "flex w-full cursor-pointer flex-col gap-1.5 rounded-md px-2 py-1.5 text-left transition-colors duration-150",
                      active
                        ? "bg-surface-selected text-foreground"
                        : "text-muted-foreground hover:bg-surface-hover/70 hover:text-foreground",
                    )}
                  >
                    <div className="flex w-full items-center gap-2">
                      <FolderGit2 className="h-3.5 w-3.5 shrink-0 opacity-75" />
                      <span className="truncate text-label font-medium">{p.id}</span>
                      <span className="ml-auto font-mono text-micro text-faint-foreground">
                        {shortSha(p.active_sha)}
                      </span>
                    </div>
                    <div className="h-1 w-full overflow-hidden rounded-full bg-border">
                      <div
                        className="h-full rounded-full bg-foreground/35 transition-[width] duration-300"
                        style={{ width: `${Math.max(4, pct)}%` }}
                      />
                    </div>
                  </button>
                );
              })
            )}
          </div>
        </div>

        <div>
          <div className="mb-1.5 px-2 text-micro font-medium text-faint-foreground">Runtimes</div>
          <div className="flex flex-col gap-0.5">
            {displayNodes.map((n) => {
              const active = (selectedNode || nodeName || displayNodes[0]) === n;
              return (
                <button
                  key={n}
                  type="button"
                  onClick={() => onSelectNode(n === displayNodes[0] && nodes.length <= 1 ? "" : n)}
                  className={cn(
                    "flex h-8 w-full cursor-pointer items-center gap-2 rounded-md px-2 text-left text-caption transition-colors duration-150",
                    active
                      ? "bg-surface/80 text-foreground"
                      : "text-muted-foreground hover:bg-surface-hover/70 hover:text-foreground",
                  )}
                >
                  <span
                    className={cn(
                      "h-1.5 w-1.5 shrink-0 rounded-full",
                      connected ? "bg-[var(--state-live)]" : "bg-[var(--state-danger)]",
                    )}
                  />
                  <Cpu className="h-3.5 w-3.5 shrink-0 opacity-70" />
                  <span className="truncate font-mono">{n}</span>
                </button>
              );
            })}
          </div>
        </div>
      </div>

      {selfUpgrade ? (
        <div className="mt-2 flex items-center justify-between rounded-lg px-2 py-2 text-micro text-muted-foreground">
          <div className="flex items-center gap-1.5">
            <span
              className={cn(
                "h-1.5 w-1.5 rounded-full",
                selfUpgrade.frozen ? "bg-[var(--state-danger)]" : "bg-[var(--state-live)]",
              )}
            />
            <span>{selfUpgrade.frozen ? "Canary Frozen" : "Canary OK"}</span>
          </div>
          <span className="font-mono tabular-nums text-faint-foreground">
            {shortSha(selfUpgrade.last_good_sha)}
          </span>
        </div>
      ) : null}
    </aside>
  );
}
