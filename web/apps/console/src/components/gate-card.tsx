import { MarkdownContent } from "@/components/markdown-content";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogDescription, DialogTitle } from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { parseDollarsToCents } from "@/lib/console";
import type { HumanGate, KoboClient, Ticket } from "@kobo/sdk";
import { formatUsd } from "@kobo/sdk";
import { useState } from "react";

/** Extra budget that lets a budget-capped ticket actually continue: what it is already over the
 *  cap, plus $10 of headroom, rounded up to $5. A flat "+$5" does nothing for a ticket $128 over. */
export function suggestedTopUpCents(ticket?: Ticket): number {
  if (!ticket) return 500;
  const over = Math.max(0, ticket.spent_cents - ticket.budget_cents);
  return Math.ceil((over + 1000) / 500) * 500;
}

export const CATEGORY_LABEL: Record<string, string> = {
  billing_budget: "超出预算",
  compliance_security: "需要你确认",
  external_auth_domain: "需要你授权",
  destructive_op: "确认危险操作",
  strategic_decision: "需要你拍板",
  research_exhausted: "智能体卡住了",
  promote_live: "上线实盘",
  plan_approval: "确认计划",
};

interface GateCardProps {
  gate: HumanGate;
  ticket?: Ticket;
  /** Shown instead of a ticket link on ticketless gates (`promote_live`). */
  projectName?: string;
  client: KoboClient;
  onResolved: (msg: string) => void;
  onOpenTicket?: (ticketId: string) => void;
  /** Inside the ticket's own page the id and title are already on screen. */
  inline?: boolean;
}

export function GateCard({
  gate,
  ticket,
  projectName,
  client,
  onResolved,
  onOpenTicket,
  inline = false,
}: GateCardProps) {
  const [busy, setBusy] = useState(false);
  const [confirming, setConfirming] = useState(false);
  const isBudget = gate.category === "billing_budget";
  // Approving a live promotion puts a venture on real money: it takes a second, explicit step.
  const isPromote = gate.category === "promote_live";
  const subject = gate.ticket_id || projectName || gate.project_id;
  const [amount, setAmount] = useState(() =>
    isBudget ? String(suggestedTopUpCents(ticket) / 100) : "",
  );
  const [note, setNote] = useState("");
  const topUp = isBudget ? (parseDollarsToCents(amount) ?? 0) : 0;

  async function resolve(approve: boolean) {
    setBusy(true);
    const base = note.trim() || (approve ? "已在 Kobo 控制台批准" : "已在 Kobo 控制台取消");
    try {
      await client.resolveGate({
        gate_id: gate.id,
        approve,
        // The gate stores no amount, so the note carries it for the decision history.
        note: approve && topUp > 0 ? `${base}（追加 ${formatUsd(topUp)}）` : base,
        extra_budget_cents: approve ? topUp : 0,
      });
      setConfirming(false);
      onResolved(
        isPromote
          ? `${subject} ${approve ? "已批准上线实盘" : "暂不上线"}`
          : `${subject} ${approve ? "继续执行" : "已取消"}`,
      );
    } catch (err) {
      onResolved(`操作失败：${err instanceof Error ? err.message : "未知错误"}`);
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="flex flex-wrap items-start justify-between gap-4 px-5 py-4">
      <div className="flex min-w-0 max-w-[72ch] flex-1 basis-64 flex-col gap-1.5">
        <div className="flex items-center gap-2 text-caption text-muted-foreground">
          <span className="h-1.5 w-1.5 rounded-full bg-[var(--state-warn)]" />
          <span className="font-medium text-[var(--state-warn)]">
            {CATEGORY_LABEL[gate.category] ?? gate.category.replace(/_/g, " ")}
          </span>
          {isPromote ? <Badge variant="danger">真实资金</Badge> : null}
          {inline ? null : <span>·</span>}
          {inline ? null : !gate.ticket_id ? (
            <span>{subject}</span>
          ) : onOpenTicket ? (
            <button
              type="button"
              className="font-mono hover:text-foreground hover:underline"
              onClick={() => onOpenTicket(gate.ticket_id)}
            >
              {gate.ticket_id}
            </button>
          ) : (
            <span className="font-mono">{gate.ticket_id}</span>
          )}
        </div>
        {ticket && !inline ? (
          <div className="text-body font-medium text-foreground">{ticket.title}</div>
        ) : null}
        {isBudget && ticket ? (
          <p className="text-label text-muted-foreground">
            已花费 <span className="text-foreground">{formatUsd(ticket.spent_cents)}</span>
            ，预算上限 {formatUsd(ticket.budget_cents)}。批准后追加 {formatUsd(topUp)}，上限变为{" "}
            {formatUsd(ticket.budget_cents + topUp)}。
          </p>
        ) : (
          <MarkdownContent content={gate.prompt} />
        )}
        <div className="mt-1 flex flex-wrap items-center gap-2">
          {isBudget ? (
            <span className="flex items-center gap-1.5 whitespace-nowrap text-label text-muted-foreground">
              追加 $
              <Input
                type="number"
                inputMode="decimal"
                min={0}
                step={5}
                aria-label="追加预算（美元）"
                value={amount}
                onChange={(e) => setAmount(e.target.value)}
                className="h-7 w-24 tabular-nums"
              />
            </span>
          ) : null}
          <Input
            aria-label="备注"
            value={note}
            onChange={(e) => setNote(e.target.value)}
            placeholder="备注（可选）"
            className="h-7 min-w-0 flex-1 basis-48"
          />
        </div>
      </div>
      <div className="flex shrink-0 items-center gap-2">
        <Button variant="outline" disabled={busy} onClick={() => void resolve(false)}>
          {isPromote ? "暂不上线" : "取消工单"}
        </Button>
        <Button
          disabled={busy || (isBudget && topUp <= 0)}
          onClick={() => (isPromote ? setConfirming(true) : void resolve(true))}
        >
          {isBudget ? `追加 ${formatUsd(topUp)} 并继续` : isPromote ? "批准上线" : "批准"}
        </Button>
      </div>
      {isPromote ? (
        <Dialog open={confirming} onOpenChange={setConfirming}>
          <DialogContent className="flex flex-col gap-3 p-5">
            <DialogTitle className="text-body font-semibold">把 {subject} 上线实盘？</DialogTitle>
            <DialogDescription className="text-label text-muted-foreground">
              批准后 Kobo 会开一个 kobo-gitops PR，合并后用真实资金运行。这一步无法自动撤回。
            </DialogDescription>
            <div className="flex justify-end gap-2">
              <Button variant="ghost" onClick={() => setConfirming(false)}>
                再想想
              </Button>
              <Button variant="destructive" disabled={busy} onClick={() => void resolve(true)}>
                确认上线实盘
              </Button>
            </div>
          </DialogContent>
        </Dialog>
      ) : null}
    </div>
  );
}
