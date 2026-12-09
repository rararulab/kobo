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
  connected: boolean;
  connLabel: string;
  autoRefresh: boolean;
  onToggleAutoRefresh: () => void;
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
  "grid h-8 w-8 pointer-coarse:size-10 shrink-0 cursor-pointer place-items-center rounded-lg text-muted-foreground transition-colors duration-150 hover:bg-surface-hover hover:text-foreground disabled:opacity-45";

/** One bar: brand, the views as tabs, and the few global actions. */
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
    <header className="shrink-0 border-b border-surface-border bg-surface">
      <div className="mx-auto flex h-14 w-full max-w-[1200px] items-center gap-3 px-3 sm:gap-6 sm:px-6">
        <button
          type="button"
          onClick={() => p.onSelectView("overview")}
          className="flex shrink-0 cursor-pointer items-center gap-2.5"
        >
          <span className="grid h-7 w-7 place-items-center rounded-lg bg-[var(--brand-solid)] text-body font-semibold text-white">
            工
          </span>
          <span className="hidden text-title-sm font-semibold sm:inline">kobo</span>
        </button>

        <nav
          ref={navRef}
          aria-label="视图"
          className="flex h-full min-w-0 flex-1 items-center overflow-x-auto [scrollbar-width:none]"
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
                  className="mx-2 h-4 w-px shrink-0 bg-surface-border"
                />
              ) : null,
              <button
                key={t.id}
                type="button"
                onClick={() => p.onSelectView(t.id)}
                aria-current={active ? "page" : undefined}
                className={cn(
                  "inline-flex h-full shrink-0 cursor-pointer items-center gap-1.5 border-b-2 border-transparent px-3 pt-0.5 transition-colors duration-150 focus-visible:-outline-offset-2",
                  t.secondary ? "text-label" : "text-body",
                  active
                    ? "border-foreground font-semibold text-foreground"
                    : "text-muted-foreground hover:text-foreground",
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

        <div className="flex shrink-0 items-center gap-0.5">
          <button
            type="button"
            onClick={p.onToggleAutoRefresh}
            title={`${p.connLabel}，${p.autoRefresh ? "点击暂停实时更新" : "点击恢复实时更新"}`}
            className="mr-1 inline-flex h-8 cursor-pointer items-center gap-1.5 px-1.5 text-label text-muted-foreground hover:text-foreground"
          >
            <span
              className={cn(
                "h-2 w-2 rounded-full",
                !p.connected
                  ? "bg-[var(--state-danger)]"
                  : p.autoRefresh
                    ? "bg-[var(--state-live)]"
                    : "bg-faint-foreground",
              )}
            />
            <span className="sr-only xl:not-sr-only">
              {!p.connected ? "已断开" : p.autoRefresh ? "在线" : "已暂停"}
            </span>
          </button>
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
      </div>
    </header>
  );
}
