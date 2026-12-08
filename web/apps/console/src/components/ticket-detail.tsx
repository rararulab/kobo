import { DeliveryCard } from "@/components/delivery-card";
import { GateCard } from "@/components/gate-card";
import { LiveRunCard } from "@/components/live-run-panel";
import { MarkdownContent } from "@/components/markdown-content";
import {
  AgentAvatar,
  KindPill,
  PriorityBars,
  StageIcon,
  TicketFlags,
} from "@/components/status-glyphs";
import { LOOP_HINT } from "@/components/top-nav";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogDescription, DialogTitle } from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import {
  CLOSED_STAGES,
  TERMINAL_STAGES,
  actionErrorText,
  collapseEvents,
  eventKindLabel,
  formatEventTime,
  parseDollarsToCents,
  plainTitle,
} from "@/lib/console";
import { plainMessage, ticketRef } from "@/lib/plain-text";
import { cn } from "@/lib/utils";
import type { HumanGate, KoboClient, Project, TicketAction, TicketLease } from "@kobo/sdk";
import {
  type ActiveRunRecord,
  type LedgerEvent,
  PIPELINE_STEPS,
  type ParsedRunRecord,
  STAGE_LABELS,
  type Ticket,
  type UsageRecord,
  formatDuration,
  formatUsd,
  getEventMessage,
  isShaPinned,
  matchesTicketId,
  selectTicketActiveRuns,
  selectTicketEvents,
  selectTicketRuns,
  shortSha,
} from "@kobo/sdk";
import {
  ArrowLeft,
  Ban,
  Check,
  ChevronDown,
  ChevronRight,
  Clock,
  Copy,
  GitCommitHorizontal,
  Loader2,
  PauseCircle,
  Pencil,
  Play,
  RotateCcw,
  Terminal,
  Wallet,
} from "lucide-react";
import { useEffect, useState } from "react";

interface TicketDetailProps {
  client: KoboClient;
  lease?: TicketLease;
  onNotify: (msg: string) => void;
  ticket: Ticket;
  runs: ParsedRunRecord[];
  activeRuns: ActiveRunRecord[];
  usage: UsageRecord[];
  events: LedgerEvent[];
  loopTriggering: boolean;
  onBack: () => void;
  onTriggerLoop: () => void;
  onCopied: () => void;
  /** A decision this ticket is waiting on, answered right here. */
  pendingGate?: HumanGate;
  onGateResolved: (msg: string) => void;
  project?: Project;
  /** A ticket action landed: toast it and refresh. */
  onChanged: (msg: string) => void;
}

/** Brief lines (or characters) shown before "展开全文". */
const BRIEF_LINES = 12;
const BRIEF_CHARS = 1200;

function RunTimelineCard({
  run,
  defaultExpanded,
  onCopied,
}: {
  run: ParsedRunRecord;
  defaultExpanded: boolean;
  onCopied: () => void;
}) {
  const [expanded, setExpanded] = useState(defaultExpanded);
  const [tab, setTab] = useState<"stdout" | "stderr">(
    run.stderr && !run.stdout ? "stderr" : "stdout",
  );

  const ok = run.exit_code === 0;
  const failed = run.exit_code !== null && run.exit_code !== 0;

  async function copyOutput() {
    const content = [
      run.command ? `$ ${run.command}` : "",
      run.stdout ? `--- STDOUT ---\n${run.stdout}` : "",
      run.stderr ? `--- STDERR ---\n${run.stderr}` : "",
    ]
      .filter(Boolean)
      .join("\n\n");
    try {
      await navigator.clipboard.writeText(content);
      onCopied();
    } catch {
      // ignore clipboard restrictions
    }
  }

  return (
    <div className="overflow-hidden rounded-xl border-[0.5px] border-surface-border bg-surface shadow-[var(--surface-shadow)]">
      <button
        type="button"
        onClick={() => setExpanded((v) => !v)}
        className="flex w-full cursor-pointer items-center gap-2.5 px-3.5 py-2.5 text-left transition-colors duration-150 hover:bg-surface-hover/70"
      >
        {expanded ? (
          <ChevronDown className="h-3.5 w-3.5 shrink-0 text-muted-foreground" />
        ) : (
          <ChevronRight className="h-3.5 w-3.5 shrink-0 text-muted-foreground" />
        )}
        <span className="rounded-md bg-surface-raised px-1.5 py-0.5 font-mono text-[10.5px] font-medium uppercase text-foreground">
          {run.stage}
        </span>
        <span className="min-w-0 flex-1 truncate font-mono text-[11.5px] text-muted-foreground">
          {run.command || run.run_id}
        </span>
        <span className="hidden items-center gap-1 font-mono text-[11px] text-faint-foreground sm:inline-flex">
          <Clock className="h-3 w-3" />
          {formatDuration(run.duration_ms)}
        </span>
        <Badge variant={ok ? "live" : failed ? "danger" : "default"}>
          {run.exit_code === null ? "日志" : `退出码 ${run.exit_code}`}
        </Badge>
      </button>

      <div className="kobo-accordion" data-open={expanded ? "true" : "false"}>
        <div>
          <div className="border-t border-surface-border bg-[var(--code-bg)]">
            <div className="flex flex-wrap items-center justify-between gap-2 border-b border-surface-border/70 px-3.5 py-2">
              <div className="flex items-center gap-1">
                <button
                  type="button"
                  onClick={() => setTab("stdout")}
                  className={cn(
                    "cursor-pointer rounded-md px-2 py-0.5 font-mono text-[11px] transition-colors",
                    tab === "stdout"
                      ? "bg-surface-selected text-foreground"
                      : "text-muted-foreground hover:text-foreground",
                  )}
                >
                  STDOUT ({run.stdout.length}B)
                </button>
                <button
                  type="button"
                  onClick={() => setTab("stderr")}
                  className={cn(
                    "cursor-pointer rounded-md px-2 py-0.5 font-mono text-[11px] transition-colors",
                    tab === "stderr"
                      ? "bg-surface-selected text-foreground"
                      : "text-muted-foreground hover:text-foreground",
                  )}
                >
                  STDERR ({run.stderr.length}B)
                </button>
              </div>
              <div className="flex items-center gap-2">
                <span className="font-mono text-[10.5px] text-faint-foreground">
                  {run.file_name}
                </span>
                <Button variant="ghost" size="sm" onClick={() => void copyOutput()}>
                  <Copy className="h-3 w-3" />
                  复制
                </Button>
              </div>
            </div>

            {run.command ? (
              <div className="border-b border-surface-border/50 px-3.5 py-1.5 font-mono text-[11px] text-primary">
                $ {run.command}
              </div>
            ) : null}

            <pre className="scrollbar-slim m-0 max-h-80 overflow-auto whitespace-pre-wrap break-words px-3.5 py-3 font-mono text-[11.5px] leading-relaxed text-muted-foreground">
              {tab === "stdout" ? run.stdout || "（stdout 为空）" : run.stderr || "（stderr 为空）"}
            </pre>
          </div>
        </div>
      </div>
    </div>
  );
}

export function TicketDetail({
  ticket,
  runs,
  activeRuns,
  usage,
  events,
  loopTriggering,
  onBack,
  onTriggerLoop,
  onCopied,
  client,
  onNotify,
  lease,
  pendingGate,
  onGateResolved,
  project,
  onChanged,
}: TicketDetailProps) {
  const stepIdx = PIPELINE_STEPS.indexOf(ticket.stage);
  const pinned = isShaPinned(ticket);
  const budgetPct =
    ticket.budget_cents > 0
      ? Math.min(100, Math.round((ticket.spent_cents / ticket.budget_cents) * 100))
      : 0;

  const ticketActiveRuns = selectTicketActiveRuns(activeRuns, ticket.id);
  const ticketRuns = selectTicketRuns(runs, ticket.id);
  const ticketUsage = usage
    .filter((u) => matchesTicketId(u.run_id, ticket.id))
    .slice()
    .reverse();
  // Refetch when telemetry shows a newer event for this ticket or its stage moves.
  const recent = selectTicketEvents(events, ticket.id);
  const history = useTicketHistory(client, ticket.id, `${ticket.stage}:${recent[0]?.seq ?? 0}`);
  const ticketEvents = selectTicketEvents(mergeBySeq(history, events), ticket.id);

  const latestUsage = ticketUsage[0] ?? null;
  // Live, cancelled and failed tickets refuse every edit; only a failed one can still be retried.
  const locked = CLOSED_STAGES.has(ticket.stage);
  const [editing, setEditing] = useState(false);

  return (
    <div className="flex h-full min-h-0 flex-col">
      <div className="flex min-h-11 shrink-0 flex-wrap items-center justify-between gap-x-2 gap-y-1 border-b border-surface-border px-4 py-1.5">
        <div className="flex min-w-0 items-center gap-2">
          <Button variant="ghost" size="sm" onClick={onBack}>
            <ArrowLeft className="h-3.5 w-3.5" />
            工单
          </Button>
          <span className="text-faint-foreground">/</span>
          <span className="font-mono text-xs font-medium text-foreground">{ticketRef(ticket)}</span>
          <KindPill kind={ticket.kind} />
        </div>
        {TERMINAL_STAGES.has(ticket.stage) ? null : (
          <div className="flex flex-wrap items-center gap-1.5">
            <TicketActions
              ticket={ticket}
              client={client}
              pendingGate={pendingGate}
              onDone={onChanged}
            />
            <Button
              size="icon"
              variant="ghost"
              className="h-7 w-7"
              disabled={loopTriggering}
              onClick={onTriggerLoop}
              title={LOOP_HINT}
              aria-label="立即推进所有项目"
            >
              {loopTriggering ? (
                <Loader2 className="h-3.5 w-3.5 animate-spin" />
              ) : (
                <Play className="h-3.5 w-3.5" />
              )}
            </Button>
          </div>
        )}
      </div>

      <div className="flex min-h-0 flex-1 flex-col overflow-y-auto lg:flex-row">
        <div className="min-w-0 flex-1 overflow-y-auto px-6 py-6 lg:px-10">
          <div className="mx-auto flex max-w-3xl flex-col gap-6">
            <div>
              <div className="mb-2 flex flex-wrap items-center gap-2">
                <StageIcon stage={ticket.stage} className="h-4 w-4" />
                <span className="text-xs font-medium text-muted-foreground">
                  {STAGE_LABELS[ticket.stage]}
                </span>
                <span className="text-faint-foreground">·</span>
                <span className="font-mono text-xs text-faint-foreground">{ticket.project_id}</span>
                <TicketFlags ticket={ticket} project={project} />
              </div>
              <div className="flex items-start gap-2">
                <h1 className="min-w-0 flex-1 text-xl font-semibold leading-tight tracking-tight text-foreground">
                  {plainTitle(ticket.title)}
                </h1>
                {locked ? null : (
                  <Button size="sm" variant="ghost" onClick={() => setEditing(true)}>
                    <Pencil className="h-3.5 w-3.5" />
                    编辑
                  </Button>
                )}
              </div>
              <EditTicketDialog
                ticket={ticket}
                client={client}
                open={editing}
                onOpenChange={setEditing}
                onDone={onChanged}
              />
            </div>

            <DeliveryCard ticket={ticket} slug={project?.repo_slug} />

            {pendingGate ? (
              <section
                aria-label="等你处理"
                className="overflow-hidden rounded-xl border border-[var(--state-warn)]/40 bg-[var(--state-warn-soft)]"
              >
                <GateCard
                  gate={pendingGate}
                  ticket={ticket}
                  client={client}
                  onResolved={onGateResolved}
                  inline
                />
              </section>
            ) : null}

            <section aria-label="需求说明" className="kobo-enter">
              <h2 className="mb-2 text-micro font-medium uppercase tracking-wider text-faint-foreground">
                说明
              </h2>
              <div className="rounded-xl border-[0.5px] border-surface-border bg-surface/60 px-5 py-4 shadow-[var(--surface-shadow)]">
                <CollapsibleBrief brief={ticket.brief || "暂无详细说明。"} />
              </div>
            </section>

            {lease ? (
              <p className="text-xs text-muted-foreground">
                工作节点 <span className="font-mono">{lease.owner}</span>{" "}
                正在处理此工单，租约到期时间{" "}
                {new Date(lease.expires_at * 1000).toLocaleTimeString()}
              </p>
            ) : null}

            <FeedbackSection ticket={ticket} client={client} onNotify={onNotify} />

            {ticketActiveRuns.length > 0 ? (
              <section aria-label="正在运行的智能体">
                <h2 className="mb-2.5 text-micro font-medium uppercase tracking-wider text-[var(--state-active)]">
                  智能体实时输出（{ticketActiveRuns.length}）
                </h2>
                <div className="flex flex-col gap-3">
                  {ticketActiveRuns.map((ar) => (
                    <LiveRunCard key={ar.run_id} run={ar} onCopied={onCopied} />
                  ))}
                </div>
              </section>
            ) : null}

            <section aria-label="流水线进度">
              <div className="mb-2 flex items-center justify-between">
                <h2 className="text-[11px] font-semibold uppercase tracking-wider text-faint-foreground">
                  流水线阶段
                </h2>
                <span className="font-mono text-[11px] text-muted-foreground">
                  {stepIdx >= 0 ? `第 ${stepIdx + 1} / ${PIPELINE_STEPS.length} 步` : ticket.stage}
                </span>
              </div>
              <div className="grid grid-cols-7 gap-1.5">
                {PIPELINE_STEPS.map((st, idx) => {
                  const done = stepIdx >= 0 && idx < stepIdx;
                  const current = idx === stepIdx;
                  return (
                    <div key={st} className="flex flex-col gap-1.5">
                      <div
                        className={cn(
                          "h-1.5 rounded-full transition-colors",
                          done && "bg-[var(--state-live)]",
                          current && "bg-[var(--state-active)]",
                          !done && !current && "bg-surface-border",
                        )}
                      />
                      <span
                        className={cn(
                          "truncate text-[10.5px]",
                          current
                            ? "font-semibold text-foreground"
                            : done
                              ? "text-muted-foreground"
                              : "text-faint-foreground",
                        )}
                      >
                        {STAGE_LABELS[st]}
                      </span>
                    </div>
                  );
                })}
              </div>
            </section>

            <section aria-label="智能体运行记录">
              <div className="mb-2.5 flex items-center justify-between">
                <div className="flex items-center gap-2">
                  <Terminal className="h-3.5 w-3.5 text-muted-foreground" />
                  <h2 className="text-[11px] font-semibold uppercase tracking-wider text-faint-foreground">
                    运行时间线（{ticketRuns.length}）
                  </h2>
                </div>
                {ticketUsage.length > 0 ? (
                  <span className="font-mono text-[11px] text-faint-foreground">
                    {ticketUsage.length} 次智能体调用
                  </span>
                ) : null}
              </div>

              {ticketRuns.length === 0 ? (
                <div className="rounded-xl border border-dashed border-surface-border px-4 py-8 text-center text-xs text-muted-foreground">
                  <code className="font-mono">{ticket.id}</code> 还没有运行记录。
                </div>
              ) : (
                <div className="flex flex-col gap-2.5">
                  {ticketRuns.map((run, idx) => (
                    <RunTimelineCard
                      key={run.file_name}
                      run={run}
                      defaultExpanded={idx === 0}
                      onCopied={onCopied}
                    />
                  ))}
                </div>
              )}
            </section>

            {ticketEvents.length > 0 ? (
              <section aria-label="动态">
                <h2 className="mb-2.5 text-[11px] font-semibold uppercase tracking-wider text-faint-foreground">
                  动态（{ticketEvents.length}）
                </h2>
                <div className="divide-y divide-surface-border/60 rounded-xl border border-surface-border bg-surface/50">
                  {collapseEvents(ticketEvents, getEventMessage)
                    .slice(0, 20)
                    .map(({ ev, count }, idx) => (
                      <div
                        key={`${idx}-${ev.seq}`}
                        className="flex items-start gap-3 px-3.5 py-2.5 text-xs"
                      >
                        <Badge variant="default" className="shrink-0 text-[10px]" title={ev.kind}>
                          {eventKindLabel(ev.kind)}
                        </Badge>
                        <span className="min-w-0 flex-1 text-foreground [overflow-wrap:anywhere]">
                          {plainMessage(getEventMessage(ev)) || ev.actor}
                          {count > 1 ? (
                            <span className="ml-1.5 tabular-nums text-muted-foreground">
                              ×{count}
                            </span>
                          ) : null}
                        </span>
                        <span className="shrink-0 font-mono text-[10.5px] text-faint-foreground">
                          {formatEventTime(ev.timestamp)}
                        </span>
                      </div>
                    ))}
                </div>
              </section>
            ) : null}
          </div>
        </div>

        <aside
          aria-label="工单属性"
          className="w-full shrink-0 border-t border-surface-border bg-surface/40 p-5 lg:w-[284px] lg:border-l lg:border-t-0"
        >
          <div className="flex flex-col gap-5">
            <div>
              <h2 className="mb-3 text-[11px] font-semibold uppercase tracking-wider text-faint-foreground">
                属性
              </h2>
              <dl className="grid grid-cols-[92px_1fr] items-center gap-y-2.5 text-xs">
                <dt className="text-muted-foreground">状态</dt>
                <dd className="flex items-center gap-1.5 font-medium text-foreground">
                  <StageIcon stage={ticket.stage} />
                  {STAGE_LABELS[ticket.stage]}
                </dd>

                <dt className="text-muted-foreground">优先级</dt>
                <PriorityField
                  ticket={ticket}
                  client={client}
                  disabled={locked}
                  onDone={onChanged}
                />

                <dt className="text-muted-foreground">项目</dt>
                <dd className="font-mono text-foreground">{ticket.project_id}</dd>

                <dt className="text-muted-foreground">执行者</dt>
                <dd className="flex items-center gap-1.5">
                  {latestUsage ? (
                    <>
                      <AgentAvatar
                        name={latestUsage.profile_id}
                        kind={latestUsage.agent_kind}
                        size="xs"
                      />
                      <span className="truncate font-mono text-[11.5px] text-foreground">
                        {latestUsage.profile_id}
                      </span>
                    </>
                  ) : (
                    <span className="text-faint-foreground">自动分配</span>
                  )}
                </dd>

                <dt className="text-muted-foreground">重试</dt>
                <dd className="font-mono text-foreground">{ticket.verify_retries}</dd>

                <dt className="text-muted-foreground">调研</dt>
                <dd className="font-mono text-foreground">{ticket.research_rounds} 轮</dd>
              </dl>
            </div>

            <div className="border-t border-surface-border pt-4">
              <div className="mb-1.5 flex items-center justify-between text-xs">
                <span className="text-muted-foreground">预算</span>
                <BudgetField ticket={ticket} client={client} disabled={locked} onDone={onChanged} />
              </div>
              <div className="h-1.5 w-full overflow-hidden rounded-full bg-surface-border">
                <div
                  className={cn(
                    "h-full rounded-full transition-[width]",
                    budgetPct > 85 ? "bg-[var(--state-warn)]" : "bg-primary",
                  )}
                  style={{ width: `${Math.max(3, budgetPct)}%` }}
                />
              </div>
            </div>

            <div className="border-t border-surface-border pt-4">
              <div className="mb-2.5 flex items-center justify-between">
                <h2 className="text-[11px] font-semibold uppercase tracking-wider text-faint-foreground">
                  SHA 锁定
                </h2>
                <Badge variant={pinned ? "live" : "default"}>{pinned ? "已锁定" : "未锁定"}</Badge>
              </div>
              <div className="flex flex-col gap-2">
                {(
                  [
                    ["候选", ticket.candidate_sha],
                    ["已验证", ticket.verified_sha],
                    ["已评审", ticket.reviewed_sha],
                    ["留出测试", ticket.holdout_sha],
                  ] as const
                ).map(([label, sha]) => {
                  const matches = Boolean(
                    sha && ticket.candidate_sha && sha === ticket.candidate_sha,
                  );
                  return (
                    <div
                      key={label}
                      className="flex items-center justify-between rounded-lg border border-surface-border/70 bg-surface px-2.5 py-1.5"
                    >
                      <span className="text-[11px] text-muted-foreground">{label}</span>
                      <span
                        className={cn(
                          "inline-flex items-center gap-1 font-mono text-[11px]",
                          matches ? "text-[var(--state-live)]" : "text-foreground",
                        )}
                      >
                        {matches ? (
                          <Check className="h-3 w-3" />
                        ) : (
                          <GitCommitHorizontal className="h-3 w-3 text-faint-foreground" />
                        )}
                        {shortSha(sha)}
                      </span>
                    </div>
                  );
                })}
              </div>
            </div>
          </div>
        </aside>
      </div>
    </div>
  );
}

function FeedbackSection({
  ticket,
  client,
  onNotify,
}: {
  ticket: Ticket;
  client: KoboClient;
  onNotify: (msg: string) => void;
}) {
  const [body, setBody] = useState("");
  const [sending, setSending] = useState(false);
  const deps = ticket.blocked_by ?? [];
  const closed = CLOSED_STAGES.has(ticket.stage);

  async function send() {
    const text = body.trim();
    if (!text) return;
    setSending(true);
    try {
      await client.commentTicket({ ticket_id: ticket.id, body: text });
      setBody("");
      onNotify(`已保存到 ${ticket.id}`);
    } catch (err) {
      onNotify(`发送失败：${err instanceof Error ? err.message : "未知错误"}`);
    } finally {
      setSending(false);
    }
  }

  return (
    <section aria-label="反馈" className="flex flex-col gap-2">
      <h2 className="text-micro font-medium uppercase tracking-wider text-faint-foreground">
        反馈
      </h2>
      {deps.length > 0 ? (
        <p className="text-xs text-muted-foreground">
          等待：<span className="font-mono">{deps.join(", ")}</span>
        </p>
      ) : null}
      {ticket.human_feedback ? (
        <div className="rounded-lg border-[0.5px] border-surface-border bg-surface/60 px-4 py-3">
          <MarkdownContent content={ticket.human_feedback} />
        </div>
      ) : null}
      <textarea
        aria-label="评论"
        value={body}
        onChange={(e) => setBody(e.target.value)}
        onKeyDown={(e) => {
          if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) void send();
        }}
        rows={3}
        disabled={closed}
        placeholder={
          closed ? "工单已结束，不再接收反馈。" : "写给智能体的反馈，下一轮开发时会带上（⌘↵ 发送）"
        }
        className="w-full resize-y rounded-md border border-input bg-background px-3 py-2 text-xs disabled:cursor-not-allowed disabled:opacity-60"
      />
      <div>
        <Button
          size="sm"
          onClick={() => void send()}
          disabled={closed || sending || !body.trim()}
          className="disabled:bg-surface-raised disabled:text-muted-foreground disabled:opacity-100"
        >
          {sending ? "发送中…" : "发送"}
        </Button>
      </div>
    </section>
  );
}

function CollapsibleBrief({ brief }: { brief: string }) {
  const [full, setFull] = useState(false);
  const lines = brief.split("\n");
  const long = lines.length > BRIEF_LINES || brief.length > BRIEF_CHARS;
  const shown =
    full || !long ? brief : lines.slice(0, BRIEF_LINES).join("\n").slice(0, BRIEF_CHARS);
  return (
    <>
      <MarkdownContent content={shown} />
      {long ? (
        <button
          type="button"
          onClick={() => setFull((v) => !v)}
          className="mt-2 cursor-pointer text-label text-[var(--brand)] hover:underline"
        >
          {full ? "收起" : "展开全文"}
        </button>
      ) : null}
    </>
  );
}

const PRIORITY_LABEL = ["紧急", "高", "普通", "低"] as const;

/** One ticket action through `POST /api/v1/tickets/actions`; errors (409 etc.) go to the toast. */
function useTicketAction(client: KoboClient, ticketId: string, onDone: (msg: string) => void) {
  const [busy, setBusy] = useState(false);
  async function run(action: TicketAction, okMsg: string): Promise<boolean> {
    setBusy(true);
    try {
      await client.ticketAction({ ticket_id: ticketId, ...action });
      onDone(`${ticketId} ${okMsg}`);
      return true;
    } catch (err) {
      onDone(`操作失败：${actionErrorText(err)}`);
      return false;
    } finally {
      setBusy(false);
    }
  }
  return { busy, run };
}

/** Per-ticket steering: retry, hold/resume, top up the budget, cancel. */
function TicketActions({
  ticket,
  client,
  pendingGate,
  onDone,
}: {
  ticket: Ticket;
  client: KoboClient;
  pendingGate?: HumanGate;
  onDone: (msg: string) => void;
}) {
  const { busy, run } = useTicketAction(client, ticket.id, onDone);
  const [dialog, setDialog] = useState<"cancel" | "budget" | null>(null);
  const [amount, setAmount] = useState("10");
  const failed = ticket.stage === "failed";
  const parked = ticket.stage === "waiting_human";
  // `retry` brings back a failed ticket, approves a parked one's gate, or sends an in-flight one
  // back to implementing (rework); `resume` needs that gate.
  const inFlight = ["researching", "verifying", "reviewing", "holdout", "releasing"].includes(
    ticket.stage,
  );
  const canRetry = failed || inFlight || (parked && Boolean(pendingGate));
  const cents = parseDollarsToCents(amount);

  async function topUp(add: number) {
    const ok = await run(
      { action: "set_budget", budget_cents: ticket.budget_cents + add },
      `已追加 ${formatUsd(add)}`,
    );
    if (!ok) return;
    setDialog(null);
    // A ticket parked on its budget only moves on once that decision is answered.
    if (pendingGate?.category === "billing_budget") await run({ action: "resume" }, "继续执行");
  }

  return (
    <>
      <Button
        size="sm"
        variant="outline"
        disabled={busy || !canRetry}
        title={canRetry ? "退回开发阶段重做，重试次数清零" : "排队中或开发中的工单无需重试"}
        onClick={() => void run({ action: "retry" }, "已重试")}
      >
        <RotateCcw className="hidden h-3.5 w-3.5 sm:block" />
        重试
      </Button>
      {parked ? (
        <Button
          size="sm"
          variant="outline"
          disabled={busy || !pendingGate}
          title="批准当前待决事项，工单继续"
          onClick={() => void run({ action: "resume" }, "继续执行")}
        >
          <Play className="hidden h-3.5 w-3.5 sm:block" />
          继续
        </Button>
      ) : (
        <Button
          size="sm"
          variant="outline"
          disabled={busy || failed}
          title={failed ? "工单已失败，先重试" : "停下来等你决定"}
          onClick={() => void run({ action: "hold" }, "已暂停，等你决定")}
        >
          <PauseCircle className="hidden h-3.5 w-3.5 sm:block" />
          暂停
        </Button>
      )}
      <Button
        size="sm"
        variant="outline"
        disabled={busy || failed}
        title={failed ? "工单已失败，先重试" : "提高这个工单的预算上限"}
        onClick={() => setDialog("budget")}
      >
        <Wallet className="hidden h-3.5 w-3.5 sm:block" />
        追加预算
      </Button>
      <Button
        size="sm"
        variant="destructive"
        disabled={busy || failed}
        onClick={() => setDialog("cancel")}
      >
        <Ban className="hidden h-3.5 w-3.5 sm:block" />
        取消工单
      </Button>

      <Dialog open={dialog !== null} onOpenChange={(o) => !o && setDialog(null)}>
        <DialogContent className="flex flex-col gap-3 p-5">
          {dialog === "cancel" ? (
            <>
              <DialogTitle className="text-body font-semibold">取消 {ticket.id}？</DialogTitle>
              <DialogDescription className="text-label text-muted-foreground">
                工单会停止所有工作并标记为已取消，之后不能恢复。
              </DialogDescription>
              <div className="flex justify-end gap-2">
                <Button variant="ghost" onClick={() => setDialog(null)}>
                  再想想
                </Button>
                <Button
                  variant="destructive"
                  disabled={busy}
                  onClick={() =>
                    void run({ action: "cancel" }, "已取消").then((ok) => ok && setDialog(null))
                  }
                >
                  确认取消
                </Button>
              </div>
            </>
          ) : (
            <>
              <DialogTitle className="text-body font-semibold">给 {ticket.id} 追加预算</DialogTitle>
              <DialogDescription className="text-label text-muted-foreground">
                已花费 {formatUsd(ticket.spent_cents)}，上限 {formatUsd(ticket.budget_cents)}
                {cents === null ? "" : `，追加后上限 ${formatUsd(ticket.budget_cents + cents)}`}。
                {pendingGate?.category === "billing_budget"
                  ? "工单正卡在预算上，追加后会继续执行。"
                  : ""}
              </DialogDescription>
              <span className="flex items-center gap-2 text-label text-muted-foreground">
                追加 $
                <Input
                  type="number"
                  inputMode="decimal"
                  min={0}
                  step={5}
                  aria-label="追加预算（美元）"
                  value={amount}
                  onChange={(e) => setAmount(e.target.value)}
                  className="w-28 tabular-nums"
                />
              </span>
              <div className="flex justify-end gap-2">
                <Button variant="ghost" onClick={() => setDialog(null)}>
                  取消
                </Button>
                <Button
                  disabled={busy || cents === null}
                  onClick={() => {
                    if (cents !== null) void topUp(cents);
                  }}
                >
                  {cents === null ? "追加" : `追加 ${formatUsd(cents)}`}
                </Button>
              </div>
            </>
          )}
        </DialogContent>
      </Dialog>
    </>
  );
}

/** Priority as a select: `set_priority` on change. */
function PriorityField({
  ticket,
  client,
  disabled,
  onDone,
}: {
  ticket: Ticket;
  client: KoboClient;
  disabled: boolean;
  onDone: (msg: string) => void;
}) {
  const { busy, run } = useTicketAction(client, ticket.id, onDone);
  return (
    <dd className="flex items-center gap-1.5 font-mono text-foreground">
      <PriorityBars priority={ticket.priority} />
      <select
        aria-label="优先级"
        value={ticket.priority}
        disabled={disabled || busy}
        onChange={(e) => {
          const p = Number(e.target.value) as 0 | 1 | 2 | 3;
          void run({ action: "set_priority", priority: p }, `优先级改为 P${p}`);
        }}
        className="h-6 cursor-pointer rounded-md border border-transparent bg-transparent px-1 text-xs text-foreground hover:border-input disabled:cursor-default disabled:hover:border-transparent"
      >
        {PRIORITY_LABEL.map((label, p) => (
          <option key={label} value={p}>
            P{p} · {label}
          </option>
        ))}
      </select>
    </dd>
  );
}

/** Budget cap edited in place: `set_budget` with the new total, never below what is spent. */
function BudgetField({
  ticket,
  client,
  disabled,
  onDone,
}: {
  ticket: Ticket;
  client: KoboClient;
  disabled: boolean;
  onDone: (msg: string) => void;
}) {
  const { busy, run } = useTicketAction(client, ticket.id, onDone);
  const [draft, setDraft] = useState<string | null>(null);
  const cents = draft === null ? null : parseDollarsToCents(draft);
  const valid = cents !== null && cents >= ticket.spent_cents;

  async function save() {
    if (cents === null || !valid) return;
    if (cents === ticket.budget_cents) return setDraft(null);
    if (await run({ action: "set_budget", budget_cents: cents }, `预算改为 ${formatUsd(cents)}`)) {
      setDraft(null);
    }
  }

  if (draft === null) {
    return (
      <span className="flex items-center gap-1">
        <span className="font-mono text-[11.5px] tabular-nums text-foreground">
          {formatUsd(ticket.spent_cents)} / {formatUsd(ticket.budget_cents)}
        </span>
        {disabled ? null : (
          <button
            type="button"
            aria-label="修改预算"
            title="修改预算"
            onClick={() => setDraft(String(ticket.budget_cents / 100))}
            className="grid h-5 w-5 cursor-pointer place-items-center rounded text-faint-foreground hover:bg-surface-hover hover:text-foreground"
          >
            <Pencil className="h-3 w-3" />
          </button>
        )}
      </span>
    );
  }
  return (
    <form
      className="flex items-center gap-1"
      onSubmit={(e) => {
        e.preventDefault();
        void save();
      }}
    >
      <span className="text-muted-foreground">$</span>
      <Input
        autoFocus
        type="number"
        inputMode="decimal"
        min={ticket.spent_cents / 100}
        step={5}
        aria-label="预算上限（美元）"
        title={valid ? "" : `不能低于已花费的 ${formatUsd(ticket.spent_cents)}`}
        value={draft}
        onChange={(e) => setDraft(e.target.value)}
        onKeyDown={(e) => e.key === "Escape" && setDraft(null)}
        className="h-6 w-20 px-1.5 text-xs tabular-nums"
      />
      <Button type="submit" size="sm" className="h-6 px-2" disabled={busy || !valid}>
        保存
      </Button>
    </form>
  );
}

/** Title and brief, edited in a dialog: `edit` sends only the fields that changed. */
function EditTicketDialog({
  ticket,
  client,
  open,
  onOpenChange,
  onDone,
}: {
  ticket: Ticket;
  client: KoboClient;
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onDone: (msg: string) => void;
}) {
  const { busy, run } = useTicketAction(client, ticket.id, onDone);
  const [title, setTitle] = useState(ticket.title);
  const [brief, setBrief] = useState(ticket.brief);
  // Reopening starts from the ticket as it is now.
  useEffect(() => {
    if (open) {
      setTitle(ticket.title);
      setBrief(ticket.brief);
    }
  }, [open, ticket.title, ticket.brief]);

  const changed = {
    ...(title.trim() && title.trim() !== ticket.title ? { title: title.trim() } : {}),
    ...(brief.trim() && brief.trim() !== ticket.brief ? { brief: brief.trim() } : {}),
  };
  const dirty = Object.keys(changed).length > 0;

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="top-[14%] flex w-[min(680px,94vw)] flex-col gap-3 p-5">
        <DialogTitle className="text-body font-semibold">编辑 {ticket.id}</DialogTitle>
        <DialogDescription className="text-label text-muted-foreground">
          改动会带进下一轮开发。
        </DialogDescription>
        <Input aria-label="标题" value={title} onChange={(e) => setTitle(e.target.value)} />
        <textarea
          aria-label="说明"
          value={brief}
          onChange={(e) => setBrief(e.target.value)}
          rows={10}
          className="w-full resize-y rounded-md border border-input bg-background px-3 py-2 text-xs leading-relaxed"
        />
        <div className="flex justify-end gap-2">
          <Button variant="ghost" onClick={() => onOpenChange(false)}>
            取消
          </Button>
          <Button
            disabled={busy || !dirty}
            onClick={() =>
              void run({ action: "edit", ...changed }, "已更新").then(
                (ok) => ok && onOpenChange(false),
              )
            }
          >
            保存
          </Button>
        </div>
      </DialogContent>
    </Dialog>
  );
}

/** The ticket's own event history from the API (telemetry holds only the newest 80 overall). */
function useTicketHistory(client: KoboClient, ticketId: string, version: string): LedgerEvent[] {
  const [history, setHistory] = useState<LedgerEvent[]>([]);
  // biome-ignore lint/correctness/useExhaustiveDependencies: `version` is the refetch trigger.
  useEffect(() => {
    let live = true;
    client
      .fetchTicketDetail(ticketId)
      .then((d) => {
        if (live) setHistory(Array.isArray(d.events) ? d.events : []);
      })
      .catch(() => {
        if (live) setHistory([]); // read-only snapshot mode: fall back to telemetry events
      });
    return () => {
      live = false;
    };
  }, [client, ticketId, version]);
  return history;
}

function mergeBySeq(a: readonly LedgerEvent[], b: readonly LedgerEvent[]): LedgerEvent[] {
  const bySeq = new Map<number, LedgerEvent>();
  for (const ev of a) bySeq.set(ev.seq, ev);
  for (const ev of b) bySeq.set(ev.seq, ev);
  return [...bySeq.values()];
}
