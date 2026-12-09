import { MarkdownContent } from "@/components/markdown-content";
import { Button } from "@/components/ui/button";
import { CLOSED_STAGES } from "@/lib/console";
import type { KoboClient } from "@kobo/sdk";
import type { Ticket } from "@kobo/sdk";
import { useState } from "react";

/** Brief lines (or characters) shown before "展开全文". */
const BRIEF_LINES = 12;
const BRIEF_CHARS = 1200;

export function FeedbackSection({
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
      <h2 className="text-label font-medium text-muted-foreground">反馈</h2>
      {deps.length > 0 ? (
        <p className="text-caption text-muted-foreground">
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
        maxLength={60_000}
        disabled={closed}
        placeholder={
          closed ? "工单已结束，不再接收反馈。" : "写给智能体的反馈，下一轮开发时会带上（⌘↵ 发送）"
        }
        className="w-full resize-y rounded-md border border-input bg-background px-3 py-2 text-caption disabled:cursor-not-allowed disabled:opacity-60"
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

export function CollapsibleBrief({ brief }: { brief: string }) {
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
