import { AgentAvatar, PriorityBars, StageIcon } from "@/components/status-glyphs";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { parseDollarsToCents } from "@/lib/console";
import { cn } from "@/lib/utils";
import { useTicketAction } from "@/pages/issues/use-ticket-action";
import type { KoboClient } from "@kobo/sdk";
import {
  STAGE_LABELS,
  type Ticket,
  type UsageRecord,
  formatUsd,
  isShaPinned,
  providerName,
  shortSha,
} from "@kobo/sdk";
import { Check, GitCommitHorizontal, Pencil } from "lucide-react";
import { useState } from "react";

const PRIORITY_LABEL = ["紧急", "高", "普通", "低"] as const;

/** The ticket's properties, budget and pinned commits. */
export function TicketSidebar({
  ticket,
  client,
  latestUsage,
  locked,
  onChanged,
}: {
  ticket: Ticket;
  client: KoboClient;
  latestUsage?: UsageRecord;
  /** A closed ticket refuses edits. */
  locked: boolean;
  onChanged: (msg: string) => void;
}) {
  const pinned = isShaPinned(ticket);
  const budgetPct =
    ticket.budget_cents > 0
      ? Math.min(100, Math.round((ticket.spent_cents / ticket.budget_cents) * 100))
      : 0;
  return (
    <aside
      aria-label="工单属性"
      className="w-full shrink-0 border-t border-surface-border bg-surface/40 p-5 lg:w-[284px] lg:border-l lg:border-t-0"
    >
      <div className="flex flex-col gap-5">
        <div>
          <h2 className="mb-3 text-label font-medium text-muted-foreground">属性</h2>
          <dl className="grid grid-cols-[92px_1fr] items-center gap-y-2.5 text-caption">
            <dt className="text-muted-foreground">状态</dt>
            <dd className="flex items-center gap-1.5 font-medium text-foreground">
              <StageIcon stage={ticket.stage} />
              {STAGE_LABELS[ticket.stage]}
            </dd>

            <dt className="text-muted-foreground">优先级</dt>
            <PriorityField ticket={ticket} client={client} disabled={locked} onDone={onChanged} />

            <dt className="text-muted-foreground">项目</dt>
            <dd className="font-mono text-foreground">{ticket.project_id}</dd>

            <dt className="text-muted-foreground">执行者</dt>
            <dd className="flex items-center gap-1.5">
              {latestUsage ? (
                <>
                  <AgentAvatar
                    name={providerName(latestUsage.agent_kind)}
                    kind={latestUsage.agent_kind}
                    size="xs"
                  />
                  <span className="truncate text-caption text-foreground">
                    {providerName(latestUsage.agent_kind)}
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
          <div className="mb-1.5 flex items-center justify-between text-caption">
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
            <h2 className="text-label font-medium text-muted-foreground">SHA 锁定</h2>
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
              const matches = Boolean(sha && ticket.candidate_sha && sha === ticket.candidate_sha);
              return (
                <div
                  key={label}
                  className="flex items-center justify-between rounded-lg border border-surface-border/70 bg-surface px-2.5 py-1.5"
                >
                  <span className="text-micro text-muted-foreground">{label}</span>
                  <span
                    className={cn(
                      "inline-flex items-center gap-1 font-mono text-micro",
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
        className="h-6 cursor-pointer rounded-md border border-transparent bg-transparent px-1 text-caption text-foreground hover:border-input disabled:cursor-default disabled:hover:border-transparent"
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
        <span className="font-mono text-micro tabular-nums text-foreground">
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
        className="h-6 w-20 px-1.5 text-caption tabular-nums"
      />
      <Button type="submit" size="sm" className="h-6 px-2" disabled={busy || !valid}>
        保存
      </Button>
    </form>
  );
}
