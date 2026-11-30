import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { cn } from "@/lib/utils";
import { Columns3, List, Menu, RefreshCw, X } from "lucide-react";
import type { RefObject } from "react";

export type IssueLayoutMode = "board" | "list";

interface TopbarProps {
  title: string;
  showLayoutToggle: boolean;
  layoutMode: IssueLayoutMode;
  selectedProject: string;
  search: string;
  searchInputRef: RefObject<HTMLInputElement | null>;
  connected: boolean;
  connLabel: string;
  autoRefresh: boolean;
  onToggleSidebar: () => void;
  onLayoutModeChange: (mode: IssueLayoutMode) => void;
  onClearProject: () => void;
  onSearchChange: (value: string) => void;
  onToggleAutoRefresh: () => void;
  onRefresh: () => void;
}

export function Topbar({
  title,
  showLayoutToggle,
  layoutMode,
  selectedProject,
  search,
  searchInputRef,
  connected,
  connLabel,
  autoRefresh,
  onToggleSidebar,
  onLayoutModeChange,
  onClearProject,
  onSearchChange,
  onToggleAutoRefresh,
  onRefresh,
}: TopbarProps) {
  return (
    <header className="sticky top-0 z-10 flex h-12 shrink-0 items-center justify-between gap-3 border-b border-surface-border bg-page-canvas px-4">
      <div className="flex min-w-0 items-center gap-2.5">
        <Button
          variant="ghost"
          size="icon"
          className="lg:hidden"
          onClick={onToggleSidebar}
          aria-label="Toggle workspace sidebar"
        >
          <Menu className="h-4 w-4" />
        </Button>

        <h1 className="truncate text-[14px] font-semibold tracking-tight text-foreground">
          {title}
        </h1>

        {selectedProject ? (
          <button type="button" onClick={onClearProject} className="cursor-pointer">
            <Badge variant="accent" className="font-mono">
              {selectedProject}
              <X className="h-3 w-3" />
            </Badge>
          </button>
        ) : null}

        {showLayoutToggle ? (
          <div
            role="tablist"
            aria-label="Issue layout mode"
            className="ml-1 inline-flex items-center rounded-lg border border-surface-border bg-surface p-0.5"
          >
            <button
              type="button"
              role="tab"
              aria-selected={layoutMode === "board"}
              onClick={() => onLayoutModeChange("board")}
              className={cn(
                "inline-flex cursor-pointer items-center gap-1.5 rounded-md px-2 py-1 text-[11.5px] font-medium transition-colors",
                layoutMode === "board"
                  ? "bg-surface-selected text-foreground shadow-2xs"
                  : "text-muted-foreground hover:text-foreground",
              )}
            >
              <Columns3 className="h-3.5 w-3.5" />
              Board
            </button>
            <button
              type="button"
              role="tab"
              aria-selected={layoutMode === "list"}
              onClick={() => onLayoutModeChange("list")}
              className={cn(
                "inline-flex cursor-pointer items-center gap-1.5 rounded-md px-2 py-1 text-[11.5px] font-medium transition-colors",
                layoutMode === "list"
                  ? "bg-surface-selected text-foreground shadow-2xs"
                  : "text-muted-foreground hover:text-foreground",
              )}
            >
              <List className="h-3.5 w-3.5" />
              List
            </button>
          </div>
        ) : null}
      </div>

      <div className="flex items-center gap-2">
        <Input
          ref={searchInputRef}
          type="search"
          value={search}
          onChange={(e) => onSearchChange(e.target.value)}
          placeholder="Filter… (/)"
          className="w-40 bg-surface transition-[width] focus:w-56"
          aria-label="Filter issues and runs"
        />

        <div className="hidden items-center gap-1.5 rounded-full border border-surface-border bg-surface px-2.5 py-1 text-[11px] text-muted-foreground md:flex">
          <span
            className={cn(
              "h-1.5 w-1.5 rounded-full",
              connected ? "bg-[var(--state-live)]" : "bg-[var(--state-danger)]",
            )}
          />
          <span className="font-mono">{connLabel}</span>
        </div>

        <Button
          variant={autoRefresh ? "secondary" : "ghost"}
          size="sm"
          onClick={onToggleAutoRefresh}
          title="Toggle 5s live polling"
        >
          Live 5s
        </Button>

        <Button
          variant="ghost"
          size="icon"
          onClick={onRefresh}
          title="Refresh now (R)"
          aria-label="Refresh"
        >
          <RefreshCw className="h-3.5 w-3.5" />
        </Button>
      </div>
    </header>
  );
}
