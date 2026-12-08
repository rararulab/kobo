import { AgentAvatar, KindPill, PriorityBars, StageIcon } from "@/components/status-glyphs";
import { cn } from "@/lib/utils";
import {
  type Ticket,
  type UsageRecord,
  formatUsd,
  groupTicketsByStage,
  isShaPinned,
  matchesTicketId,
  shortSha,
} from "@kobo/sdk";
import { Check, ChevronDown, GitCommitHorizontal } from "lucide-react";
import { useState } from "react";

/** Rows shown per stage before "Show N more" (Live alone grows without bound). */
const COLLAPSED_ROWS = 6;

interface PipelineViewProps {
  tickets: Ticket[];
  usage: UsageRecord[];
  selectedTicketId: string;
  onSelectTicket: (id: string) => void;
}

function findLatestAgent(ticketId: string, usage: UsageRecord[]): UsageRecord | null {
  for (let i = usage.length - 1; i >= 0; i--) {
    const u = usage[i];
    if (u && matchesTicketId(u.run_id, ticketId)) return u;
  }
  return null;
}

export function PipelineView({
  tickets,
  usage,
  selectedTicketId,
  onSelectTicket,
}: PipelineViewProps) {
  const groups = groupTicketsByStage(tickets);
  const [expanded, setExpanded] = useState<Record<string, boolean>>({});

  if (groups.length === 0) {
    return (
      <div className="px-6 py-20 text-center">
        <h2 className="mb-1.5 text-body font-semibold text-foreground">No matching issues</h2>
        <p className="mx-auto max-w-[46ch] text-caption text-muted-foreground">
          Press <kbd className="rounded bg-muted px-1.5 py-0.5 font-mono text-micro">C</kbd> to
          create an issue or decompose a requirement.
        </p>
      </div>
    );
  }

  return (
    <div className="flex flex-col gap-6">
      {groups.map((g) => (
        <section key={g.stage} aria-label={`${g.label} issues`}>
          <div className="mb-2 flex items-center gap-2 px-1">
            <span className="text-caption font-semibold uppercase tracking-[0.08em] text-muted-foreground">
              {g.label}
            </span>
            <span className="text-caption tabular-nums text-faint-foreground">
              {g.tickets.length}
            </span>
          </div>

          <div className="divide-y divide-border overflow-hidden rounded-2xl border border-surface-border bg-surface shadow-[var(--surface-shadow)]">
            {(expanded[g.stage] ? g.tickets : g.tickets.slice(0, COLLAPSED_ROWS)).map((t) => {
              const over = t.budget_cents > 0 && t.spent_cents > t.budget_cents;
              const pinned = isShaPinned(t);
              const latestUsage = findLatestAgent(t.id, usage);

              return (
                <button
                  key={t.id}
                  type="button"
                  onClick={() => onSelectTicket(t.id)}
                  className={cn(
                    "grid w-full cursor-pointer grid-cols-[18px_minmax(0,1fr)_auto] items-center gap-3 px-4 py-3 text-left transition-colors duration-150 hover:bg-surface-hover",
                    selectedTicketId === t.id && "bg-surface-selected",
                  )}
                >
                  <StageIcon stage={t.stage} />
                  <span className="min-w-0">
                    <span className="block truncate text-body text-foreground">{t.title}</span>
                    <span className="mt-0.5 flex items-center gap-1.5 text-caption text-muted-foreground">
                      <PriorityBars priority={t.priority} />
                      <span className="font-mono">{t.id}</span>
                      {t.next_step ? <span className="truncate">· {t.next_step}</span> : null}
                      {over ? (
                        <span className="shrink-0 text-[var(--state-warn)]">
                          · {formatUsd(t.spent_cents)} of {formatUsd(t.budget_cents)}
                        </span>
                      ) : null}
                    </span>
                  </span>

                  <div className="flex items-center gap-3">
                    <span className="hidden sm:inline-flex">
                      <KindPill kind={t.kind} />
                    </span>
                    {latestUsage ? (
                      <div className="hidden items-center gap-1.5 sm:flex">
                        <AgentAvatar
                          name={latestUsage.profile_id}
                          kind={latestUsage.agent_kind}
                          size="xs"
                        />
                        <span className="max-w-[96px] truncate text-caption text-muted-foreground">
                          {latestUsage.profile_id}
                        </span>
                      </div>
                    ) : null}
                    <span
                      className={cn(
                        "hidden w-[74px] items-center justify-end gap-1 font-mono text-caption sm:inline-flex",
                        pinned ? "text-[var(--state-live)]" : "text-faint-foreground",
                      )}
                    >
                      {t.candidate_sha ? (
                        pinned ? (
                          <Check className="h-3 w-3 shrink-0" />
                        ) : (
                          <GitCommitHorizontal className="h-3 w-3 shrink-0" />
                        )
                      ) : null}
                      {shortSha(t.candidate_sha)}
                    </span>
                  </div>
                </button>
              );
            })}
            {g.tickets.length > COLLAPSED_ROWS ? (
              <button
                type="button"
                onClick={() => setExpanded((e) => ({ ...e, [g.stage]: !e[g.stage] }))}
                className="flex w-full cursor-pointer items-center justify-center gap-1 py-2.5 text-label text-muted-foreground hover:text-foreground"
              >
                {expanded[g.stage] ? "Show less" : `Show ${g.tickets.length - COLLAPSED_ROWS} more`}
                <ChevronDown
                  className={cn(
                    "h-3.5 w-3.5 transition-transform",
                    expanded[g.stage] && "rotate-180",
                  )}
                />
              </button>
            ) : null}
          </div>
        </section>
      ))}
    </div>
  );
}
