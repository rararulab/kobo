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

/** What the ▶ button does. */
export const LOOP_HINT = "立即推进：让工厂现在就检查并推进所有项目（平时会自动运行）";

const iconBtn =
  "grid h-8 w-8 shrink-0 cursor-pointer place-items-center rounded-lg text-muted-foreground transition-colors duration-150 hover:bg-surface-hover hover:text-foreground disabled:opacity-45";

/** One bar: brand, the views as a segmented control, and the few global actions. */
export function TopNav(p: TopNavProps) {
  const nav = useRef<HTMLElement | null>(null);
  // biome-ignore lint/correctness/useExhaustiveDependencies: `view` moves aria-current
  useEffect(() => {
    nav.current
      ?.querySelector("[aria-current]")
      ?.scrollIntoView({ block: "nearest", inline: "center" });
  }, [p.view]);
  return (
    // Below lg the tabs get their own full-width line, so all of them fit a phone.
    <header className="flex shrink-0 flex-wrap items-center gap-x-3 px-3 pb-1 sm:px-5 lg:h-14 lg:flex-nowrap lg:pb-0">
      <button
        type="button"
        onClick={() => p.onSelectView("overview")}
        title="回到总览"
        aria-label="回到总览"
        className="flex h-12 min-w-10 shrink-0 cursor-pointer items-center gap-2"
      >
        <span className="grid h-7 w-7 place-items-center rounded-lg bg-primary text-label font-bold text-primary-foreground">
          工
        </span>
        <span className="hidden text-title-sm font-semibold tracking-tight sm:inline">kobo</span>
      </button>

      <nav
        ref={nav}
        aria-label="视图"
        className="scrollbar-slim order-last flex w-full min-w-0 items-center overflow-x-auto rounded-xl bg-[var(--seg-track)] p-1 lg:order-none lg:mx-auto lg:w-auto lg:gap-0.5"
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
                className="mx-1 hidden h-4 w-px shrink-0 bg-surface-border lg:block"
              />
            ) : null,
            <button
              key={t.id}
              type="button"
              onClick={() => p.onSelectView(t.id)}
              aria-current={active ? "page" : undefined}
              className={cn(
                "relative inline-flex h-8 min-w-10 shrink-0 grow cursor-pointer items-center justify-center gap-1.5 rounded-lg px-1 text-caption transition-[background-color,color] duration-150 sm:text-label lg:grow-0 lg:px-4",
                !t.secondary && "lg:text-body",
                active
                  ? "bg-surface text-foreground shadow-[var(--surface-shadow)]"
                  : t.secondary
                    ? "text-faint-foreground hover:text-foreground"
                    : "text-muted-foreground hover:text-foreground",
              )}
            >
              {t.label}
              {badge > 0 ? (
                <span
                  className={cn(
                    "rounded-full px-1.5 text-micro font-medium tabular-nums max-lg:absolute max-lg:top-0 max-lg:right-0 max-lg:px-1 max-lg:text-[10px] max-lg:leading-3.5",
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

      <div className="ml-auto flex shrink-0 items-center gap-0.5 lg:ml-0">
        <button
          type="button"
          onClick={p.onOpenComposer}
          className="hidden h-8 cursor-pointer items-center gap-1.5 rounded-lg px-2.5 text-label font-medium text-foreground transition-colors duration-150 hover:bg-surface-hover md:inline-flex"
        >
          <Plus className="h-4 w-4" />
          新需求
        </button>
        <button
          type="button"
          onClick={p.onTriggerLoop}
          disabled={p.loopTriggering}
          title={LOOP_HINT}
          aria-label="立即推进所有项目"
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
