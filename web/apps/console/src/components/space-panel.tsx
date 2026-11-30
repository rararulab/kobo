import type { ConsoleView } from "@/components/app-rail";
import { Badge } from "@/components/ui/badge";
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
  { id: "gates", label: "Human Gates", icon: Inbox },
  { id: "gateway", label: "Agents & Runtimes", icon: Bot },
  { id: "incidents", label: "Autopilots & Ops", icon: Activity },
  { id: "receipts", label: "Execution Runs", icon: Terminal },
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
        "flex w-[228px] shrink-0 flex-col bg-app-shell px-2.5 py-2.5 select-none",
        "max-lg:fixed max-lg:bottom-0 max-lg:left-[52px] max-lg:top-0 max-lg:z-30 max-lg:border-r max-lg:border-surface-border max-lg:shadow-2xl",
        !open && "max-lg:hidden",
      )}
    >
      <div className="mb-2.5 flex items-center justify-between px-1.5">
        <div className="min-w-0">
          <div className="truncate text-[13px] font-semibold tracking-tight text-foreground">
            Kobo Studio
          </div>
          <div className="truncate font-mono text-[10.5px] text-faint-foreground">
            rararulab/kobo
          </div>
        </div>
        <button
          type="button"
          onClick={onOpenCommand}
          title="Command Palette (⌘K)"
          className="inline-flex h-6 cursor-pointer items-center gap-1 rounded-md border border-surface-border bg-surface px-1.5 font-mono text-[10px] text-muted-foreground transition-colors hover:bg-surface-hover hover:text-foreground"
        >
          <Search className="h-3 w-3" />
          ⌘K
        </button>
      </div>

      <div className="mb-3 grid grid-cols-[1fr_auto] gap-1.5">
        <button
          type="button"
          onClick={onOpenComposer}
          className="inline-flex h-8 cursor-pointer items-center justify-center gap-1.5 rounded-lg border border-surface-border bg-surface px-2.5 text-xs font-medium text-foreground shadow-2xs transition-colors hover:bg-surface-hover"
        >
          <Plus className="h-3.5 w-3.5 text-primary" />
          New Issue
        </button>
        <button
          type="button"
          disabled={loopTriggering}
          onClick={onTriggerLoop}
          title="Trigger autonomous factory loop now"
          className="inline-flex h-8 cursor-pointer items-center justify-center gap-1 rounded-lg border border-surface-border bg-surface px-2.5 text-xs font-medium text-muted-foreground transition-colors hover:border-primary/40 hover:bg-surface-hover hover:text-foreground disabled:opacity-50"
        >
          {loopTriggering ? (
            <Loader2 className="h-3.5 w-3.5 animate-spin text-primary" />
          ) : (
            <Play className="h-3.5 w-3.5 text-[var(--state-live)]" />
          )}
        </button>
      </div>

      <div className="flex flex-1 flex-col gap-4 overflow-y-auto pr-0.5">
        <div>
          <div className="mb-1 px-2 text-[10.5px] font-medium uppercase tracking-wider text-faint-foreground">
            Workspace
          </div>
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
                    "flex w-full cursor-pointer items-center gap-2 rounded-lg px-2 py-1.5 text-left text-[12.5px] transition-colors",
                    active
                      ? "bg-surface-selected font-medium text-foreground"
                      : "text-muted-foreground hover:bg-surface-hover hover:text-foreground",
                  )}
                >
                  <Icon className="h-3.5 w-3.5 shrink-0 opacity-80" />
                  <span className="truncate">{item.label}</span>
                  <span
                    className={cn(
                      "ml-auto rounded px-1.5 py-[1px] font-mono text-[10.5px] tabular-nums",
                      item.id === "gates" && cnt > 0
                        ? "bg-[var(--state-warn-soft)] text-[var(--state-warn)]"
                        : item.id === "incidents" && cnt > 0
                          ? "bg-[var(--state-danger-soft)] text-[var(--state-danger)]"
                          : "text-faint-foreground",
                    )}
                  >
                    {cnt}
                  </span>
                </button>
              );
            })}
          </div>
        </div>

        <div>
          <div className="mb-1 px-2 text-[10.5px] font-medium uppercase tracking-wider text-faint-foreground">
            Runtimes
          </div>
          <div className="flex flex-col gap-0.5">
            {displayNodes.map((n) => {
              const active = (selectedNode || nodeName || displayNodes[0]) === n;
              return (
                <button
                  key={n}
                  type="button"
                  onClick={() => onSelectNode(n === displayNodes[0] && nodes.length <= 1 ? "" : n)}
                  className={cn(
                    "flex w-full cursor-pointer items-center gap-2 rounded-lg px-2 py-1.5 text-left text-[12px] transition-colors",
                    active
                      ? "bg-surface text-foreground"
                      : "text-muted-foreground hover:bg-surface-hover hover:text-foreground",
                  )}
                >
                  <span
                    className={cn(
                      "h-1.5 w-1.5 shrink-0 rounded-full",
                      connected ? "bg-[var(--state-live)]" : "bg-[var(--state-danger)]",
                    )}
                  />
                  <Cpu className="h-3.5 w-3.5 shrink-0 opacity-70" />
                  <span className="truncate font-mono text-[11.5px]">{n}</span>
                </button>
              );
            })}
          </div>
        </div>

        <div>
          <div className="mb-1 flex items-center justify-between px-2">
            <span className="text-[10.5px] font-medium uppercase tracking-wider text-faint-foreground">
              Projects
            </span>
            {selectedProject ? (
              <button
                type="button"
                onClick={() => onToggleProject(selectedProject)}
                className="cursor-pointer text-[10.5px] text-primary hover:underline"
              >
                All
              </button>
            ) : null}
          </div>
          <div className="flex flex-col gap-1">
            {projects.length === 0 ? (
              <div className="px-2 py-1 text-[11.5px] text-faint-foreground">No projects yet</div>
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
                      "flex w-full cursor-pointer flex-col gap-1 rounded-lg px-2 py-1.5 text-left transition-colors",
                      active
                        ? "bg-surface-selected text-foreground"
                        : "text-muted-foreground hover:bg-surface-hover hover:text-foreground",
                    )}
                  >
                    <div className="flex w-full items-center gap-1.5">
                      <FolderGit2 className="h-3.5 w-3.5 shrink-0 opacity-75" />
                      <span className="truncate text-[12px] font-medium">{p.id}</span>
                      <span className="ml-auto font-mono text-[10px] text-faint-foreground">
                        {shortSha(p.active_sha)}
                      </span>
                    </div>
                    <div className="h-1 w-full overflow-hidden rounded-full bg-surface-border/60">
                      <div
                        className="h-full rounded-full bg-primary/70 transition-[width]"
                        style={{ width: `${Math.max(4, pct)}%` }}
                      />
                    </div>
                  </button>
                );
              })
            )}
          </div>
        </div>
      </div>

      {selfUpgrade ? (
        <div className="mt-2 rounded-lg border border-surface-border bg-surface px-2.5 py-2">
          <div className="flex items-center justify-between gap-2">
            <span className="text-[11px] font-medium text-muted-foreground">Self-Upgrade</span>
            <Badge variant={selfUpgrade.frozen ? "danger" : "live"}>
              {selfUpgrade.frozen ? "FROZEN" : "Canary OK"}
            </Badge>
          </div>
          <div className="mt-1 flex items-center justify-between font-mono text-[10.5px] text-faint-foreground">
            <span>{shortSha(selfUpgrade.last_good_sha)}</span>
            <span>
              {selfUpgrade.upgrades_succeeded}✓ / {selfUpgrade.upgrades_rolled_back}↩
            </span>
          </div>
        </div>
      ) : null}
    </aside>
  );
}
