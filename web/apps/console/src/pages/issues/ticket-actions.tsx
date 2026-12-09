import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogDescription, DialogTitle } from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { parseDollarsToCents } from "@/lib/console";
import { useTicketAction } from "@/pages/issues/use-ticket-action";
import type { HumanGate, KoboClient } from "@kobo/sdk";
import { type Ticket, formatUsd } from "@kobo/sdk";
import { Ban, PauseCircle, Play, RotateCcw, Wallet } from "lucide-react";
import { useEffect, useState } from "react";

/** Per-ticket steering: retry, hold/resume, top up the budget, cancel. */
export function TicketActions({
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

/** Title and brief, edited in a dialog: `edit` sends only the fields that changed. */
export function EditTicketDialog({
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
          className="w-full resize-y rounded-md border border-input bg-background px-3 py-2 text-caption leading-relaxed"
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
