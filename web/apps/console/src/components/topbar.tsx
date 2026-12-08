import { cn } from "@/lib/utils";
import type { Project } from "@kobo/sdk";
import { Columns3, List, Search } from "lucide-react";
import type { RefObject } from "react";

export type IssueLayoutMode = "board" | "list";

interface TopbarProps {
  /** One plain sentence saying what this view is for. */
  lead: string;
  showLayoutToggle: boolean;
  layoutMode: IssueLayoutMode;
  projects: Project[];
  selectedProject: string;
  /** Open (not live, not cancelled) issues per project id. */
  projectCounts?: Record<string, number>;
  search: string;
  searchInputRef: RefObject<HTMLInputElement | null>;
  connected: boolean;
  connLabel: string;
  autoRefresh: boolean;
  onLayoutModeChange: (mode: IssueLayoutMode) => void;
  onToggleProject: (projectId: string) => void;
  onSearchChange: (value: string) => void;
  onToggleAutoRefresh: () => void;
}

const segBtn = (active: boolean) =>
  cn(
    "inline-flex h-7 cursor-pointer items-center gap-1.5 rounded-md px-2.5 text-label transition-[background-color,color] duration-150",
    active
      ? "bg-surface text-foreground shadow-[var(--surface-shadow)]"
      : "text-muted-foreground hover:text-foreground",
  );

/** The page header under the nav: what the view is for, then its filters. */
export function Topbar(p: TopbarProps) {
  return (
    <div className="flex flex-col gap-3 px-3 pt-2 pb-5 sm:px-6">
      <p className="text-body text-muted-foreground">{p.lead}</p>
      <div className="flex flex-wrap items-center gap-2">
        {p.projects.length > 1
          ? [{ id: "", name: "All projects" }, ...p.projects].map((proj) => (
              <button
                key={proj.id || "all"}
                type="button"
                aria-pressed={p.selectedProject === proj.id}
                onClick={() => p.onToggleProject(proj.id)}
                className={cn(
                  "flex h-7 cursor-pointer items-center gap-1.5 rounded-full border px-3 text-label transition-colors duration-150",
                  p.selectedProject === proj.id
                    ? "border-[var(--brand)] bg-[var(--state-active-soft)] text-foreground"
                    : "border-surface-border bg-surface text-muted-foreground hover:text-foreground",
                )}
              >
                {proj.name || proj.id}
                {proj.id && p.projectCounts ? (
                  <span className="tabular-nums text-faint-foreground">
                    {p.projectCounts[proj.id] ?? 0}
                  </span>
                ) : null}
              </button>
            ))
          : null}

        <div className="relative flex items-center">
          <Search className="pointer-events-none absolute left-2.5 h-3.5 w-3.5 text-faint-foreground" />
          <input
            ref={p.searchInputRef}
            type="search"
            value={p.search}
            onChange={(e) => p.onSearchChange(e.target.value)}
            placeholder="Filter  /"
            aria-label="Filter issues and runs"
            className="h-7 w-40 rounded-lg border border-surface-border bg-surface pl-8 pr-2.5 text-label text-foreground placeholder:text-faint-foreground focus:w-56 focus:outline-none focus:ring-2 focus:ring-ring/40 transition-[width] duration-150"
          />
        </div>

        {p.showLayoutToggle ? (
          <div
            role="tablist"
            aria-label="Issue layout"
            className="inline-flex items-center rounded-lg bg-[var(--seg-track)] p-0.5"
          >
            <button
              type="button"
              role="tab"
              aria-selected={p.layoutMode === "list"}
              onClick={() => p.onLayoutModeChange("list")}
              className={segBtn(p.layoutMode === "list")}
            >
              <List className="h-3.5 w-3.5" />
              List
            </button>
            <button
              type="button"
              role="tab"
              aria-selected={p.layoutMode === "board"}
              onClick={() => p.onLayoutModeChange("board")}
              className={segBtn(p.layoutMode === "board")}
            >
              <Columns3 className="h-3.5 w-3.5" />
              Board
            </button>
          </div>
        ) : null}

        <button
          type="button"
          onClick={p.onToggleAutoRefresh}
          title={p.autoRefresh ? "Live updates on — click to pause" : "Paused — click to resume"}
          className="ml-auto inline-flex cursor-pointer items-center gap-1.5 text-caption text-muted-foreground hover:text-foreground"
        >
          <span
            className={cn(
              "h-1.5 w-1.5 rounded-full",
              !p.connected
                ? "bg-[var(--state-danger)]"
                : p.autoRefresh
                  ? "bg-[var(--state-live)]"
                  : "bg-faint-foreground",
            )}
          />
          {p.autoRefresh ? "live" : "paused"} · <span className="tabular-nums">{p.connLabel}</span>
        </button>
      </div>
    </div>
  );
}
