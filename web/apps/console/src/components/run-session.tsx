import { MarkdownContent } from "@/components/markdown-content";
import { type ToolCall, describeRun, sessionBlocks, summarizeCalls } from "@/lib/runs";
import { cn } from "@/lib/utils";
import type { KoboClient, ParsedRunRecord, RunStepRow } from "@kobo/sdk";
import { ChevronRight } from "lucide-react";
import { useEffect, useMemo, useRef, useState } from "react";

const PAGE = 500;
/** `limits.max_run_steps`: the backend keeps no more than this per run. */
const MAX_STEPS = 4000;

/** A run's steps, followed while it is live. Null until the first answer, [] when none were kept. */
function useRunSteps(client: KoboClient, runId: string, live: boolean): RunStepRow[] | null {
  const [rows, setRows] = useState<RunStepRow[] | null>(null);
  const seen = useRef<RunStepRow[]>([]);

  useEffect(() => {
    let stopped = false;
    let timer = 0;
    async function load() {
      let wait = 2000;
      try {
        for (let page = 0; page <= MAX_STEPS / PAGE; page++) {
          const next = await client.fetchRunSteps(runId, seen.current.at(-1)?.seq ?? 0);
          if (stopped) return;
          seen.current = [...seen.current, ...next];
          if (next.length < PAGE) break;
        }
      } catch {
        wait = 15_000; // an older backend has no steps
      }
      if (stopped) return;
      setRows(seen.current);
      if (live) timer = window.setTimeout(() => void load(), wait);
    }
    void load();
    return () => {
      stopped = true;
      window.clearTimeout(timer);
    };
  }, [client, runId, live]);

  return rows;
}

/**
 * A run as a conversation: what the agent said, its tool calls folded in between, the raw output
 * last. Give it `key={run.run_id}`.
 */
export function RunSession({
  run,
  client,
  live = false,
  className,
}: {
  run: ParsedRunRecord;
  client: KoboClient;
  live?: boolean;
  className?: string;
}) {
  const rows = useRunSteps(client, run.run_id, live);
  const blocks = useMemo(() => sessionBlocks(rows ?? []), [rows]);
  const story = describeRun(run);
  const raw = (story.tone === "danger" ? [run.stderr, run.stdout] : [run.stdout, run.stderr])
    .filter((s) => s.trim())
    .join("\n\n");
  const full = (rows?.length ?? 0) >= MAX_STEPS;
  // The steps already end with the agent's last words.
  const showDetail = !live && story.detail !== "" && (!story.said || blocks.length === 0 || full);
  const readable = blocks.length > 0 || story.said || story.unavailable;

  const box = useRef<HTMLDivElement | null>(null);
  const atEnd = useRef(true);
  const newest = rows?.at(-1)?.seq ?? run.stdout.length;
  useEffect(() => {
    const el = box.current;
    if (live && newest > 0 && el && atEnd.current) el.scrollTop = el.scrollHeight;
  }, [live, newest]);

  return (
    <section
      ref={box}
      // biome-ignore lint/a11y/noNoninteractiveTabindex: a scroll area has to be reachable by keyboard
      tabIndex={0}
      aria-label={`${[story.who, story.what].filter(Boolean).join(" ")}过程 ${run.run_id}`}
      onScroll={(e) => {
        const el = e.currentTarget;
        atEnd.current = el.scrollHeight - el.scrollTop - el.clientHeight < 40;
      }}
      className={cn("scrollbar-slim flex flex-col gap-4 overflow-y-auto px-4 py-4", className)}
    >
      {blocks.map((b, i) =>
        b.kind === "text" ? (
          <MarkdownContent key={b.seq} content={b.text} className="max-w-[72ch] break-words" />
        ) : (
          <ToolGroup key={b.seq} calls={b.calls} active={live && i === blocks.length - 1} />
        ),
      )}
      {full ? (
        <p className="text-caption text-muted-foreground">
          过程太长，只保存了前 {MAX_STEPS} 步。下面是最后的结果。
        </p>
      ) : null}
      {showDetail ? (
        story.said ? (
          <MarkdownContent content={story.detail} className="max-w-[72ch] break-words" />
        ) : (
          <p className="max-w-[72ch] break-words text-body text-foreground">{story.detail}</p>
        )
      ) : null}
      {!live && raw ? (
        <RawOutput key={readable ? "fold" : "open"} run={run} raw={raw} open={!readable} />
      ) : null}
      {live && blocks.length === 0 ? (
        <pre className="m-0 whitespace-pre-wrap break-words font-mono text-caption text-muted-foreground">
          {raw || "刚开始，还没有输出。"}
        </pre>
      ) : null}
      {!live && !raw && rows?.length === 0 ? (
        <p className="text-caption text-muted-foreground">这次运行没有留下输出。</p>
      ) : null}
    </section>
  );
}

const SUMMARY =
  "flex cursor-pointer list-none items-center gap-2 rounded-lg px-2 py-1.5 text-caption text-muted-foreground transition-colors hover:bg-surface-hover [&::-webkit-details-marker]:hidden";

function ToolGroup({ calls, active }: { calls: ToolCall[]; active: boolean }) {
  // Null until the reader decides: the group being worked on is open, the others closed.
  const [choice, setChoice] = useState<boolean | null>(null);
  const open = choice ?? active;
  const failed = calls.filter((c) => c.failed).length;
  return (
    <div className="rounded-xl border-[0.5px] border-surface-border">
      <button
        type="button"
        aria-expanded={open}
        onClick={() => setChoice(!open)}
        className={cn(SUMMARY, "w-full text-left")}
      >
        <Chevron open={open} />
        <span className="min-w-0 flex-1">{summarizeCalls(calls)}</span>
        {failed > 0 ? (
          <span className="shrink-0 text-[var(--state-danger)]">{failed} 次出错</span>
        ) : null}
      </button>
      {open ? (
        <div className="border-t-[0.5px] border-surface-border p-1">
          {calls.map((c) => (
            <details key={c.seq} className={cn("group", c.sub && "pl-5")}>
              <summary className={SUMMARY}>
                <ChevronRight className="h-3.5 w-3.5 shrink-0 transition-transform group-open:rotate-90" />
                <span className={cn("shrink-0", c.failed && "text-[var(--state-danger)]")}>
                  {c.label}
                </span>
                <span className="min-w-0 flex-1 truncate font-mono text-foreground">
                  {c.text.split("\n")[0]}
                </span>
              </summary>
              <pre className="m-0 mb-1 ml-7 whitespace-pre-wrap break-words rounded-lg bg-[var(--code-bg)] px-3 py-2 font-mono text-micro leading-relaxed text-muted-foreground">
                <span className="text-foreground">{c.text}</span>
                {c.output ? `\n\n${c.output}` : ""}
              </pre>
            </details>
          ))}
        </div>
      ) : null}
    </div>
  );
}

function Chevron({ open }: { open: boolean }) {
  return (
    <ChevronRight
      className={cn("h-3.5 w-3.5 shrink-0 transition-transform", open && "rotate-90")}
    />
  );
}

function RawOutput({ run, raw, open }: { run: ParsedRunRecord; raw: string; open: boolean }) {
  return (
    <details className="group" open={open}>
      <summary className={SUMMARY}>
        <ChevronRight className="h-3.5 w-3.5 shrink-0 transition-transform group-open:rotate-90" />
        原始输出
      </summary>
      <pre className="m-0 mt-1 whitespace-pre-wrap break-words rounded-xl bg-[var(--code-bg)] px-3.5 py-3 font-mono text-micro leading-relaxed text-muted-foreground">
        {run.command ? <span className="text-foreground">{`$ ${run.command}\n\n`}</span> : null}
        {raw}
      </pre>
    </details>
  );
}
