import { Button } from "@/components/ui/button";
import { cn } from "@/lib/utils";
import {
  type AuthUser,
  type NodeSummary,
  type Project,
  type SelfUpgradeState,
  shortSha,
} from "@kobo/sdk";
import {
  Activity,
  Command,
  FileTerminal,
  GitBranch,
  LogOut,
  Plus,
  ShieldAlert,
  Sparkles,
} from "lucide-react";

export type ConsoleView = "pipeline" | "gates" | "gateway" | "incidents" | "receipts";

export interface SidebarCounts {
  pipeline: number;
  gates: number;
  usage: number;
  incidents: number;
  receipts: number;
}

interface SidebarProps {
  open: boolean;
  view: ConsoleView;
  nodeName: string;
  nodes: NodeSummary[];
  selectedNode: string;
  projects: Project[];
  selectedProject: string;
  counts: SidebarCounts;
  selfUpgrade?: SelfUpgradeState;
  authUser?: AuthUser | null;
  authMode?: "github-oauth" | "local";
  onSelectView: (v: ConsoleView) => void;
  onSelectNode: (name: string) => void;
  onToggleProject: (pid: string) => void;
  onOpenComposer: () => void;
  onOpenCommand: () => void;
}

const NAV_ITEMS: {
  id: ConsoleView;
  label: string;
  key: keyof SidebarCounts;
  dotClass: string;
  Icon: typeof Activity;
}[] = [
  {
    id: "pipeline",
    label: "Active Pipeline",
    key: "pipeline",
    dotClass: "bg-[var(--state-active)]",
    Icon: GitBranch,
  },
  {
    id: "gates",
    label: "Human Gates",
    key: "gates",
    dotClass: "bg-[var(--state-warn)]",
    Icon: ShieldAlert,
  },
  { id: "gateway", label: "Agent Gateway", key: "usage", dotClass: "bg-primary", Icon: Sparkles },
  {
    id: "incidents",
    label: "Incidents & Feed",
    key: "incidents",
    dotClass: "bg-[var(--state-danger)]",
    Icon: Activity,
  },
  {
    id: "receipts",
    label: "Receipts & Logs",
    key: "receipts",
    dotClass: "bg-muted-foreground",
    Icon: FileTerminal,
  },
];

export function Sidebar({
  open,
  view,
  nodeName,
  nodes,
  selectedNode,
  projects,
  selectedProject,
  counts,
  selfUpgrade,
  authUser,
  authMode,
  onSelectView,
  onSelectNode,
  onToggleProject,
  onOpenComposer,
  onOpenCommand,
}: SidebarProps) {
  return (
    <aside
      aria-label="Primary navigation"
      className={cn(
        "flex h-full w-[236px] shrink-0 flex-col gap-3 overflow-y-auto border-r border-border bg-sidebar p-2.5",
        "max-lg:fixed max-lg:inset-y-0 max-lg:left-0 max-lg:z-20 max-lg:transition-transform",
        open ? "max-lg:translate-x-0" : "max-lg:-translate-x-full",
      )}
    >
      <div className="flex items-center justify-between px-1.5 py-1">
        <div className="flex min-w-0 items-center gap-2">
          <span className="grid h-6 w-6 shrink-0 place-items-center rounded bg-primary text-xs font-semibold text-primary-foreground">
            工
          </span>
          <div className="flex min-w-0 flex-col">
            <span className="text-[13px] font-semibold leading-tight">Kobo</span>
            <span className="truncate font-mono text-[11px] text-muted-foreground">{nodeName}</span>
          </div>
        </div>
        <Button variant="outline" size="sm" onClick={onOpenCommand} title="Command palette (Cmd+K)">
          <Command className="h-3 w-3" />
          <span className="font-mono text-[10px]">K</span>
        </Button>
      </div>

      <Button variant="outline" className="w-full justify-between" onClick={onOpenComposer}>
        <span className="flex items-center gap-1.5">
          <Plus className="h-3.5 w-3.5" />
          New ticket / Ask
        </span>
        <kbd className="rounded border border-border px-1 font-mono text-[10px] text-muted-foreground">
          C
        </kbd>
      </Button>

      <nav className="flex flex-col gap-0.5" aria-label="Views">
        {NAV_ITEMS.map(({ id, label, key, dotClass }) => (
          <button
            key={id}
            type="button"
            onClick={() => onSelectView(id)}
            className={cn(
              "flex w-full items-center gap-2 rounded-md px-2 py-1.5 text-left text-xs transition-colors cursor-pointer",
              view === id
                ? "bg-accent font-medium text-foreground"
                : "text-muted-foreground hover:bg-accent/60 hover:text-foreground",
            )}
          >
            <span className={cn("h-1.5 w-1.5 shrink-0 rounded-full", dotClass)} />
            <span className="flex-1 truncate">{label}</span>
            <span className="font-mono text-[11px] tabular-nums text-muted-foreground">
              {counts[key]}
            </span>
          </button>
        ))}
      </nav>

      <div className="flex flex-col gap-1 pt-1">
        <div className="px-2 text-[11px] font-medium text-muted-foreground">Nodes</div>
        {nodes.length === 0 ? (
          <div className="px-2 py-1 text-[11px] text-muted-foreground">Local node</div>
        ) : (
          nodes.map((n) => (
            <button
              key={n.name}
              type="button"
              onClick={() => onSelectNode(n.name)}
              className={cn(
                "flex w-full items-center justify-between gap-2 rounded px-2 py-1 text-left text-xs transition-colors cursor-pointer",
                (selectedNode || nodeName) === n.name
                  ? "bg-primary/15 text-foreground"
                  : "text-muted-foreground hover:bg-accent/60 hover:text-foreground",
              )}
            >
              <span className="flex min-w-0 items-center gap-1.5">
                <span className="h-1.5 w-1.5 shrink-0 rounded-full bg-[var(--state-live)]" />
                <span className="truncate font-mono text-[11.5px]">{n.name}</span>
              </span>
            </button>
          ))
        )}
      </div>

      <div className="flex flex-col gap-1 pt-1">
        <div className="px-2 text-[11px] font-medium text-muted-foreground">Projects</div>
        {projects.length === 0 ? (
          <div className="px-2 py-1 text-[11px] text-muted-foreground">No projects</div>
        ) : (
          projects.map((p) => (
            <button
              key={p.id}
              type="button"
              onClick={() => onToggleProject(p.id)}
              className={cn(
                "flex w-full items-center justify-between gap-2 rounded px-2 py-1 text-left text-xs transition-colors cursor-pointer",
                selectedProject === p.id
                  ? "bg-primary/15 text-foreground"
                  : "text-muted-foreground hover:bg-accent/60 hover:text-foreground",
              )}
            >
              <span className="flex min-w-0 items-center gap-1.5">
                <span className="font-mono text-[11px] text-muted-foreground">{p.id}</span>
                <span className="truncate">{p.name}</span>
              </span>
              <span className="shrink-0 font-mono text-[11px] text-muted-foreground">
                {shortSha(p.active_sha)}
              </span>
            </button>
          ))
        )}
      </div>

      <div className="mt-auto flex flex-col gap-1 border-t border-border pt-2">
        <div className="flex items-center gap-2 px-2 py-1 text-[11.5px] text-muted-foreground">
          <span
            className={cn(
              "h-2 w-2 shrink-0 rounded-full",
              selfUpgrade?.frozen ? "bg-[var(--state-danger)]" : "bg-[var(--state-live)]",
            )}
          />
          <span className="truncate">
            {selfUpgrade?.frozen
              ? `Canary frozen (${selfUpgrade.consecutive_failures} fails)`
              : `Canary ok · ${selfUpgrade?.upgrades_succeeded ?? 0} promoted`}
          </span>
        </div>
        {authUser ? (
          <div className="flex items-center justify-between gap-2 px-2 py-1 text-[11.5px]">
            <span className="truncate font-mono text-muted-foreground">@{authUser.login}</span>
            {authMode === "github-oauth" ? (
              <Button variant="ghost" size="sm" asChild title="Sign out">
                <a href="/auth/logout" aria-label="Sign out">
                  <LogOut className="h-3 w-3" />
                </a>
              </Button>
            ) : null}
          </div>
        ) : null}
      </div>
    </aside>
  );
}
