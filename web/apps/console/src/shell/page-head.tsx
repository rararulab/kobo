import { cn } from "@/lib/utils";
import { NightHead } from "@/street/street";
import type { Project } from "@kobo/sdk";
import { Columns3, List, Search } from "lucide-react";
import type { RefObject } from "react";

export type IssueLayoutMode = "board" | "list";

interface PageHeadProps {
  title: string;
  /** One plain sentence saying what this view is for. */
  lead: string;
  /** Tickets in progress at each workshop, see `streetCounts`. */
  streetCounts: number[];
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
  onLayoutModeChange: (mode: IssueLayoutMode) => void;
  onToggleProject: (projectId: string) => void;
  onSearchChange: (value: string) => void;
}

const segBtn = (active: boolean) =>
  cn(
    "inline-flex h-7 cursor-pointer items-center gap-1.5 rounded-md px-2.5 text-label transition-[background-color,color] duration-150",
    active
      ? "bg-[var(--seg-active)] text-foreground shadow-[var(--surface-shadow)]"
      : "text-muted-foreground hover:text-foreground",
  );

/** The page header under the nav: what the view is for, then its filters. */
export function PageHead(p: PageHeadProps) {
  return (
    <div className="mb-6">
      <NightHead counts={p.streetCounts}>
        <h1 className="text-figure font-semibold text-foreground">{p.title}</h1>
        <p className="mt-1.5 text-body text-muted-foreground">{p.lead}</p>
      </NightHead>
      <div
        className={cn(
          "flex flex-wrap items-center gap-2 px-3 pt-5 sm:px-6",
          !p.showFilters && !p.showLayoutToggle && "hidden",
        )}
      >
        {p.showFilters && p.projects.length > 1
          ? [{ id: "", name: "全部项目" }, ...p.projects].map((proj) => (
              <button
                key={proj.id || "all"}
                type="button"
                aria-pressed={p.selectedProject === proj.id}
                onClick={() => p.onToggleProject(proj.id)}
                className={cn(
                  "flex h-8 cursor-pointer items-center gap-1.5 rounded-lg border px-3 text-label transition-colors duration-150",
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
            className="h-8 w-40 rounded-lg border border-surface-border bg-surface pl-8 pr-2.5 text-label text-foreground placeholder:text-faint-foreground focus:w-56 focus:outline-none focus:ring-2 focus:ring-ring/40 transition-[width] duration-150"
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
      </div>
    </div>
  );
}
