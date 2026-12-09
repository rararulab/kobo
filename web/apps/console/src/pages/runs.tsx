import { LiveRunCard } from "@/components/live-run-panel";
import { RunLine } from "@/components/run-line";
import { RunSession } from "@/components/run-session";
import { Button } from "@/components/ui/button";
import { formatEventTime, plainTitle } from "@/lib/console";
import { type RunGroup, groupRuns } from "@/lib/runs";
import { cn } from "@/lib/utils";
import {
  type ActiveRunRecord,
  type KoboClient,
  type ParsedRunRecord,
  type Ticket,
  formatDuration,
} from "@kobo/sdk";
import { ArrowUpRight } from "lucide-react";

interface RunsPageProps {
  runs: ParsedRunRecord[];
  activeRuns: ActiveRunRecord[];
  tickets: Ticket[];
  client: KoboClient;
  search: string;
  selectedName: string;
  onSelect: (name: string) => void;
  onSelectTicket: (ticketId: string) => void;
}

/** When it ran and for how long; older backends do not say when. */
function runTime(run: ParsedRunRecord): string {
  const took = run.duration_ms === null ? "" : `用时 ${formatDuration(run.duration_ms)}`;
  return [formatEventTime(run.started_at ?? 0), took].filter(Boolean).join("，");
}

export function RunsPage({
  runs,
  activeRuns,
  tickets,
  client,
  search,
  selectedName,
  onSelect,
  onSelectTicket,
}: RunsPageProps) {
  const titles = new Map(tickets.map((t) => [t.id, plainTitle(t.title)]));
  const titleOf = (g: RunGroup) => {
    const ids = new Set(g.runs.map((r) => r.ticket_id));
    if (ids.size > 1) return `影响 ${ids.size} 个工单`;
    const run = g.runs[0];
    return titles.get(run?.ticket_id ?? "") ?? (run?.ticket_id || run?.run_id || "");
  };

  const q = search.trim().toLowerCase();
  const groups = groupRuns(
    runs.filter(
      (r) =>
        !q ||
        [r.run_id, titles.get(r.ticket_id) ?? "", r.command, r.stdout, r.stderr].some((s) =>
          s.toLowerCase().includes(q),
        ),
    ),
  );
  const active =
    groups.find((g) => g.runs.some((r) => r.run_id === selectedName)) ?? groups[0] ?? null;
  const shown = active?.runs.find((r) => r.run_id === selectedName) ?? active?.runs[0];

  return (
    <div className="flex flex-col gap-4">
      {activeRuns.map((r) => (
        <LiveRunCard key={r.run_id} run={r} client={client} />
      ))}
      <div className="grid grid-cols-1 overflow-hidden rounded-2xl border border-surface-border bg-surface shadow-[var(--surface-shadow)] lg:h-[calc(100vh-11rem)] lg:min-h-[420px] lg:grid-cols-[360px_1fr]">
        <div className="scrollbar-slim max-h-[45vh] divide-y divide-surface-border/50 overflow-y-auto border-b border-surface-border lg:max-h-none lg:border-b-0 lg:border-r">
          {groups.map((g) => {
            const newest = g.runs[0];
            if (!newest) return null;
            return (
              <button
                key={newest.run_id}
                type="button"
                aria-current={g === active}
                onClick={() => onSelect(newest.run_id)}
                className={cn(
                  "flex w-full cursor-pointer flex-col gap-1 px-4 py-3 text-left transition-colors hover:bg-surface-hover",
                  g === active && "bg-surface-selected",
                )}
              >
                <span className="line-clamp-2 text-body font-medium text-foreground">
                  {titleOf(g)}
                </span>
                <RunLine
                  story={g.story}
                  times={g.runs.length}
                  className="text-caption text-muted-foreground"
                />
              </button>
            );
          })}
          {groups.length === 0 ? (
            <p className="px-4 py-12 text-center text-caption text-muted-foreground">
              {q ? "没有匹配的运行记录。" : "还没有运行记录。"}
            </p>
          ) : null}
        </div>

        {active && shown ? (
          <div className="flex min-h-0 min-w-0 flex-col">
            <div className="flex flex-wrap items-start justify-between gap-x-4 gap-y-2 border-b border-surface-border px-4 py-3">
              <div className="min-w-0">
                <h2 className="text-title-sm font-medium text-foreground">
                  {titles.get(shown.ticket_id) ?? titleOf(active)}
                </h2>
                <p className="mt-1 text-caption text-muted-foreground">
                  <RunLine story={active.story} />
                </p>
                <p className="mt-1 text-caption text-muted-foreground">{runTime(shown)}</p>
                {active.story.outcome === "没登录" ? (
                  <p className="mt-1 text-caption text-foreground">
                    到
                    <a href="#/agents" className="mx-1 underline underline-offset-2">
                      智能体
                    </a>
                    页重新登录，之后 Kobo 会自己接着做。
                  </p>
                ) : null}
              </div>
              <div className="flex items-center gap-2">
                {active.runs.length > 1 ? (
                  <select
                    aria-label="选择其中一次运行"
                    value={shown.run_id}
                    onChange={(e) => onSelect(e.target.value)}
                    className="h-8 max-w-48 rounded-lg border border-surface-border bg-surface px-2 text-caption text-foreground"
                  >
                    {active.runs.map((r, i) => (
                      <option key={r.run_id} value={r.run_id}>
                        {`第 ${active.runs.length - i} 次 ${r.ticket_id}`}
                      </option>
                    ))}
                  </select>
                ) : null}
                {shown.ticket_id ? (
                  <Button
                    variant="secondary"
                    size="sm"
                    onClick={() => onSelectTicket(shown.ticket_id)}
                  >
                    打开工单
                    <ArrowUpRight className="h-3 w-3" />
                  </Button>
                ) : null}
              </div>
            </div>
            <RunSession key={shown.run_id} run={shown} client={client} className="min-h-0 flex-1" />
          </div>
        ) : null}
      </div>
    </div>
  );
}
