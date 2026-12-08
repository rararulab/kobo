import { Section } from "@/components/ui/section";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { dailyCapCents, spendByProject, spendDays } from "@/lib/console";
import { cn } from "@/lib/utils";
import {
  type KoboClient,
  type Project,
  type SpendReport,
  agentDisplayName,
  formatUsd,
} from "@kobo/sdk";
import { useEffect, useState } from "react";

const WINDOWS = [7, 14, 30] as const;
/** Bar colours, one per project in ledger order. */
const PALETTE = [
  "var(--brand)",
  "var(--state-live)",
  "var(--state-warn)",
  "var(--pr-merged)",
  "var(--state-danger)",
  "var(--muted-foreground)",
];
const ESTIMATE_HINT = "按运行时长估算，不是账单金额";

/** Dollars, prefixed "约" with a tooltip when any of it is a duration estimate. */
function Money({ cents, estimated }: { cents: number; estimated: number }) {
  if (estimated <= 0) return <span className="tabular-nums">{formatUsd(cents)}</span>;
  return (
    <span
      className="cursor-help tabular-nums"
      title={`${ESTIMATE_HINT}（${formatUsd(estimated)}）`}
    >
      约 {formatUsd(cents)}
    </span>
  );
}

const segBtn = (active: boolean) =>
  cn(
    "inline-flex h-7 cursor-pointer items-center rounded-md px-2.5 text-label transition-[background-color,color] duration-150",
    active
      ? "bg-surface text-foreground shadow-[var(--surface-shadow)]"
      : "text-muted-foreground hover:text-foreground",
  );

export function SpendView({ client, projects }: { client: KoboClient; projects: Project[] }) {
  const [days, setDays] = useState<number>(14);
  const [report, setReport] = useState<SpendReport | null>(null);
  const [error, setError] = useState("");

  useEffect(() => {
    let live = true;
    client
      .fetchSpend(days)
      .then((r) => {
        if (!live) return;
        setReport(r);
        setError("");
      })
      .catch((err) => {
        if (live) setError(err instanceof Error ? err.message : "加载失败");
      });
    return () => {
      live = false;
    };
  }, [client, days]);

  const order = projects.map((p) => p.id);
  const color = (id: string) => {
    const i = order.indexOf(id);
    return PALETTE[(i < 0 ? order.length : i) % PALETTE.length];
  };
  const name = (id: string) => projects.find((p) => p.id === id)?.name || id || "未归属";

  const switcher = (
    <div className="inline-flex items-center rounded-lg bg-[var(--seg-track)] p-0.5">
      {WINDOWS.map((d) => (
        <button
          key={d}
          type="button"
          aria-pressed={days === d}
          onClick={() => setDays(d)}
          className={segBtn(days === d)}
        >
          {d} 天
        </button>
      ))}
    </div>
  );

  if (!report) {
    return (
      <div className="flex flex-col gap-4">
        <div>{switcher}</div>
        <div className="px-6 py-16 text-center text-label text-muted-foreground">
          {error ? `无法加载花费：${error}` : "加载中…"}
        </div>
      </div>
    );
  }

  const bars = spendDays(report, order);
  const perProject = spendByProject(report);
  const today = bars[bars.length - 1];
  const max = Math.max(1, ...bars.map((b) => b.cents));
  // Legend: projects that spent anything in the window, in ledger order.
  const spent = [...perProject].filter(([, s]) => s.cents > 0).map(([id]) => id);
  const chartProjects = [
    ...order.filter((id) => spent.includes(id)),
    ...spent.filter((id) => !order.includes(id)),
  ];
  const labelEvery = bars.length > 14 ? 5 : bars.length > 7 ? 2 : 1;

  return (
    <div className="flex flex-col gap-8">
      <div className="flex flex-wrap items-end gap-x-10 gap-y-4">
        <div>
          <div className="text-caption text-muted-foreground">近 {report.days} 天</div>
          <div className="text-title-lg font-semibold">
            <Money cents={report.total_cents} estimated={report.estimated_cents} />
          </div>
        </div>
        <div>
          <div className="text-caption text-muted-foreground">今天（UTC）</div>
          <div className="text-title-lg font-semibold">
            <Money cents={today?.cents ?? 0} estimated={today?.estimated_cents ?? 0} />
          </div>
        </div>
        {report.estimated_share > 0 ? (
          <div className="text-caption text-muted-foreground" title={ESTIMATE_HINT}>
            其中 {Math.round(report.estimated_share * 100)}% 是估算
          </div>
        ) : null}
        <div className="ml-auto">{switcher}</div>
      </div>

      {report.total_cents === 0 ? (
        <p className="text-body text-muted-foreground">近 {report.days} 天没有产生花费。</p>
      ) : (
        <Section label="每日花费">
          <div className="px-4 pt-5 pb-3">
            <div className="flex h-40 items-end gap-[3px]">
              {bars.map((b) => (
                <div
                  key={b.day}
                  className="flex h-full min-w-0 flex-1 flex-col justify-end"
                  title={`${b.day}：${b.estimated_cents > 0 ? "约 " : ""}${formatUsd(b.cents)}${b.parts
                    .map((p) => `\n${name(p.project_id)} ${formatUsd(p.cents)}`)
                    .join("")}`}
                >
                  <div
                    className="flex flex-col-reverse overflow-hidden rounded-t-[3px]"
                    style={{ height: `${(b.cents / max) * 100}%` }}
                  >
                    {b.parts.map((p) => (
                      <div
                        key={p.project_id}
                        style={{
                          height: `${b.cents ? (p.cents / b.cents) * 100 : 0}%`,
                          background: color(p.project_id),
                        }}
                      />
                    ))}
                  </div>
                  {b.cents === 0 ? <div className="h-px bg-surface-border" /> : null}
                </div>
              ))}
            </div>
            <div className="mt-1.5 flex gap-[3px]">
              {bars.map((b, i) => (
                <div
                  key={b.day}
                  className="min-w-0 flex-1 overflow-visible whitespace-nowrap text-center font-mono text-[10px] text-faint-foreground"
                >
                  {(bars.length - 1 - i) % labelEvery === 0 ? b.day.slice(5) : ""}
                </div>
              ))}
            </div>
            {chartProjects.length > 0 ? (
              <div className="mt-3 flex flex-wrap gap-x-4 gap-y-1 text-caption text-muted-foreground">
                {chartProjects.map((id) => (
                  <span key={id} className="inline-flex items-center gap-1.5">
                    <span className="h-2 w-2 rounded-sm" style={{ background: color(id) }} />
                    {name(id)}
                  </span>
                ))}
              </div>
            ) : null}
          </div>
        </Section>
      )}

      <Section label="按项目">
        <Table>
          <TableHeader>
            <TableRow>
              <TableHead>项目</TableHead>
              <TableHead className="text-right">近 {report.days} 天</TableHead>
              <TableHead className="text-right">累计 / 预算</TableHead>
              <TableHead className="text-right">每日上限</TableHead>
              <TableHead>今天</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            {projects.map((p) => {
              const s = perProject.get(p.id);
              const cap = dailyCapCents(p);
              const todayCents = s?.today_cents ?? 0;
              const pct = cap ? Math.min(100, (todayCents / cap) * 100) : 0;
              return (
                <TableRow key={p.id}>
                  <TableCell>
                    <span className="inline-flex items-center gap-1.5">
                      <span className="h-2 w-2 rounded-sm" style={{ background: color(p.id) }} />
                      {p.name || p.id}
                    </span>
                  </TableCell>
                  <TableCell className="text-right">
                    <Money cents={s?.cents ?? 0} estimated={s?.estimated_cents ?? 0} />
                  </TableCell>
                  <TableCell className="text-right tabular-nums">
                    {formatUsd(p.spent_cents)} / {formatUsd(p.budget_cents)}
                  </TableCell>
                  <TableCell className="text-right tabular-nums">
                    {cap === null ? "不限" : formatUsd(cap)}
                  </TableCell>
                  <TableCell>
                    <div className="flex items-center gap-2">
                      <span className="w-14 tabular-nums">{formatUsd(todayCents)}</span>
                      {cap ? (
                        <div className="h-1.5 w-20 overflow-hidden rounded-full bg-surface-border">
                          <div
                            className={cn(
                              "h-full rounded-full",
                              pct >= 100
                                ? "bg-[var(--state-danger)]"
                                : pct > 80
                                  ? "bg-[var(--state-warn)]"
                                  : "bg-primary",
                            )}
                            style={{ width: `${Math.max(2, pct)}%` }}
                          />
                        </div>
                      ) : null}
                    </div>
                  </TableCell>
                </TableRow>
              );
            })}
          </TableBody>
        </Table>
      </Section>

      <Section label="按智能体">
        {report.by_profile.length === 0 ? (
          <div className="px-4 py-8 text-center text-label text-muted-foreground">
            这段时间没有智能体调用。
          </div>
        ) : (
          <Table>
            <TableHeader>
              <TableRow>
                <TableHead>智能体</TableHead>
                <TableHead className="text-right">花费</TableHead>
                <TableHead className="text-right">调用</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {report.by_profile.map((p) => (
                <TableRow key={p.profile_id}>
                  <TableCell>
                    {agentDisplayName({ id: p.profile_id, kind: p.agent_kind }) || "—"}
                    <span className="ml-2 hidden text-caption text-faint-foreground sm:inline">
                      {p.profile_id}
                    </span>
                  </TableCell>
                  <TableCell className="text-right">
                    <Money cents={p.cents} estimated={p.estimated_cents} />
                  </TableCell>
                  <TableCell className="text-right tabular-nums">{p.attempts}</TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
        )}
      </Section>
    </div>
  );
}
