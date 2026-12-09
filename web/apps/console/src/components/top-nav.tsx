import { Button } from "@/components/ui/button";
import type { ThemeMode } from "@/hooks/use-theme";
import { cn } from "@/lib/utils";
import type { AuthUser } from "@kobo/sdk";
import { Loader2, LogOut, Moon, Play, Plus, RefreshCw, Search, Sun } from "lucide-react";
import { useEffect, useRef } from "react";

export type ConsoleView =
  | "overview"
  | "pipeline"
  | "gates"
  | "projects"
  | "spend"
  | "gateway"
  | "incidents"
  | "receipts";

/** Founder views first; `secondary` ones are drill-down detail, set apart after a divider. */
export const VIEW_TABS: { id: ConsoleView; label: string; secondary?: boolean }[] = [
  { id: "overview", label: "总览" },
  { id: "projects", label: "项目" },
  { id: "gateway", label: "智能体" },
  { id: "gates", label: "待办" },
  { id: "spend", label: "花费" },
  { id: "incidents", label: "运维" },
  { id: "pipeline", label: "工单", secondary: true },
  { id: "receipts", label: "运行记录", secondary: true },
];

interface TopNavProps {
  view: ConsoleView;
  /** Shown next to a tab only when it asks for attention (pending gates, open incidents). */
  badges: Partial<Record<ConsoleView, number>>;
  theme: ThemeMode;
  syncing: boolean;
  loopTriggering: boolean;
  authUser?: AuthUser | null;
  authMode?: "github-oauth" | "local";
  onSelectView: (view: ConsoleView) => void;
  onOpenCommand: () => void;
  onOpenComposer: () => void;
  onTriggerLoop: () => void;
  onRefresh: () => void;
  onToggleTheme: () => void;
}

const iconBtn =
  "grid h-8 w-8 shrink-0 cursor-pointer place-items-center rounded-lg text-muted-foreground transition-colors duration-150 hover:bg-surface-hover hover:text-foreground disabled:opacity-45";

/** One bar: brand, the views as a segmented control, and the few global actions. */
export function TopNav(p: TopNavProps) {
  // On a phone the tabs scroll sideways: keep the current one in sight.
  const navRef = useRef<HTMLElement>(null);
  // biome-ignore lint/correctness/useExhaustiveDependencies: a new view, or a badge widening the tabs, is the trigger
  useEffect(() => {
    navRef.current
      ?.querySelector('[aria-current="page"]')
      ?.scrollIntoView({ block: "nearest", inline: "center" });
  }, [p.view, p.badges.gates, p.badges.incidents]);
  return (
    <header className="mx-auto flex h-14 w-full max-w-[1120px] shrink-0 items-center gap-3 px-3 sm:px-6 lg:grid lg:grid-cols-[1fr_auto_1fr]">
      <button
        type="button"
        onClick={() => p.onSelectView("overview")}
        className="flex shrink-0 cursor-pointer items-center gap-2 justify-self-start"
      >
        <span className="grid h-7 w-7 place-items-center rounded-lg bg-primary text-label font-semibold text-primary-foreground">
          工
        </span>
        <span className="hidden text-title-sm font-semibold tracking-tight sm:inline">kobo</span>
      </button>

      <nav
        ref={navRef}
        aria-label="视图"
        className="scrollbar-slim mx-auto flex min-w-0 items-center gap-0.5 overflow-x-auto rounded-xl bg-[var(--seg-track)] p-1"
      >
        {VIEW_TABS.map((t, i) => {
          const active = p.view === t.id;
          const badge = p.badges[t.id] ?? 0;
          const divider = t.secondary && !VIEW_TABS[i - 1]?.secondary;
          return [
            divider ? (
              <span
                key={`${t.id}-divider`}
                aria-hidden
                className="mx-1 h-4 w-px shrink-0 bg-surface-border"
              />
            ) : null,
            <button
              key={t.id}
              type="button"
              onClick={() => p.onSelectView(t.id)}
              aria-current={active ? "page" : undefined}
              className={cn(
                "inline-flex h-8 shrink-0 cursor-pointer items-center gap-1.5 rounded-lg px-3 transition-[background-color,color] duration-150 sm:px-3.5",
                t.secondary ? "text-label" : "text-body",
                active
                  ? "bg-[var(--seg-active)] text-foreground shadow-[var(--surface-shadow)]"
                  : t.secondary
                    ? "text-muted-foreground hover:text-foreground"
                    : "text-foreground/80 hover:text-foreground",
              )}
            >
              {t.label}
              {badge > 0 ? (
                <span
                  className={cn(
                    "rounded-full px-1.5 text-micro font-medium tabular-nums",
                    t.id === "incidents"
                      ? "bg-[var(--state-danger-soft)] text-[var(--state-danger)]"
                      : "bg-[var(--state-warn-soft)] text-[var(--state-warn)]",
                  )}
                >
                  {badge}
                </span>
              ) : null}
            </button>,
          ];
        })}
      </nav>

      <div className="flex shrink-0 items-center gap-0.5 justify-self-end">
        <Button onClick={p.onOpenComposer} className="mr-1.5 hidden md:inline-flex">
          <Plus className="h-4 w-4" />
          新需求
        </Button>
        <button
          type="button"
          onClick={p.onTriggerLoop}
          disabled={p.loopTriggering}
          title="立即运行工厂循环"
          aria-label="立即运行工厂循环"
          className={cn(iconBtn, "hidden md:grid")}
        >
          {p.loopTriggering ? (
            <Loader2 className="h-4 w-4 animate-spin" />
          ) : (
            <Play className="h-4 w-4" />
          )}
        </button>
        <button
          type="button"
          onClick={p.onOpenCommand}
          title="搜索与命令 (⌘K)"
          aria-label="搜索与命令"
          className={iconBtn}
        >
          <Search className="h-4 w-4" />
        </button>
        <button
          type="button"
          onClick={p.onRefresh}
          title="刷新 (R)"
          aria-label="刷新"
          className={cn(iconBtn, "hidden sm:grid")}
        >
          <RefreshCw className={cn("h-4 w-4", p.syncing && "animate-spin")} />
        </button>
        <button
          type="button"
          onClick={p.onToggleTheme}
          title="切换主题 (T)"
          aria-label="切换主题"
          className={iconBtn}
        >
          {p.theme === "dark" ? <Sun className="h-4 w-4" /> : <Moon className="h-4 w-4" />}
        </button>
        {p.authUser && p.authMode === "github-oauth" ? (
          <a
            href="/auth/logout"
            title={`已登录为 @${p.authUser.login}，点击退出`}
            aria-label="退出登录"
            className={cn(iconBtn, "hidden sm:grid")}
          >
            <LogOut className="h-4 w-4" />
          </a>
        ) : null}
      </div>
    </header>
  );
}
