import { cn } from "@/lib/utils";
import type { Project } from "@kobo/sdk";
import { Columns3, List, Search } from "lucide-react";
import type { RefObject } from "react";

export type IssueLayoutMode = "board" | "list";

interface TopbarProps {
  /** One plain sentence saying what this view is for. */
  lead: string;
  showLayoutToggle: boolean;
  /** Project chips and search; hidden on views that do not filter by them. */
  showFilters: boolean;
  layoutMode: IssueLayoutMode;
  projects: Project[];
  selectedProject: string;
  /** Per project id: open (not live, cancelled or failed) issues, and all issues. */
  projectCounts?: Record<string, { active: number; total: number }>;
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
      ? "bg-[var(--seg-active)] text-foreground shadow-[var(--surface-shadow)]"
      : "text-muted-foreground hover:text-foreground",
  );

/** The page header under the nav: what the view is for, then its filters. */
export function Topbar(p: TopbarProps) {
  // Without filters the sentence and the live status share one line, as in DESIGN.md.
  const compact = !p.showFilters && !p.showLayoutToggle;
  const lead = <p className="min-w-0 flex-1 text-body text-muted-foreground">{p.lead}</p>;
  return (
    <div className="flex flex-col gap-3 px-3 pt-2 pb-5 sm:px-6">
      {compact ? null : lead}
      <div className="flex flex-wrap items-center gap-2">
        {compact ? lead : null}
        {p.showFilters && p.projects.length > 1
          ? [{ id: "", name: "全部项目" }, ...p.projects].map((proj) => (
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
                  <span className="tabular-nums text-caption">
                    <span className="text-muted-foreground">
                      进行中 {p.projectCounts[proj.id]?.active ?? 0}
                    </span>
                    <span className="text-faint-foreground">
                      {" "}
                      / 共 {p.projectCounts[proj.id]?.total ?? 0}
                    </span>
                  </span>
                ) : null}
              </button>
            ))
          : null}

        <div className={cn("relative flex items-center", !p.showFilters && "hidden")}>
          <Search className="pointer-events-none absolute left-2.5 h-3.5 w-3.5 text-faint-foreground" />
          <input
            ref={p.searchInputRef}
            type="search"
            value={p.search}
            onChange={(e) => p.onSearchChange(e.target.value)}
            placeholder="筛选  /"
            aria-label="筛选工单和运行记录"
            className="h-7 w-40 rounded-lg border border-surface-border bg-surface pl-8 pr-2.5 text-label text-foreground placeholder:text-faint-foreground focus:w-56 focus:outline-none focus:ring-2 focus:ring-ring/40 transition-[width] duration-150"
          />
        </div>

        {p.showLayoutToggle ? (
          <div
            role="tablist"
            aria-label="工单布局"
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
              列表
            </button>
            <button
              type="button"
              role="tab"
              aria-selected={p.layoutMode === "board"}
              onClick={() => p.onLayoutModeChange("board")}
              className={segBtn(p.layoutMode === "board")}
            >
              <Columns3 className="h-3.5 w-3.5" />
              看板
            </button>
          </div>
        ) : null}

        <button
          type="button"
          onClick={p.onToggleAutoRefresh}
          title={p.autoRefresh ? "实时更新已开启，点击暂停" : "已暂停，点击恢复"}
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
          {!p.connected ? "已断开" : p.autoRefresh ? "在线" : "已暂停"}
          {p.connected ? (
            <span className="hidden tabular-nums sm:inline">· {p.connLabel}</span>
          ) : null}
        </button>
      </div>
    </div>
  );
}
