import type { ConsoleView } from "@/components/top-nav";
import { Dialog, DialogContent, DialogDescription, DialogTitle } from "@/components/ui/dialog";
import { plainTitle } from "@/lib/console";
import { ticketRef } from "@/lib/plain-text";
import { STAGE_LABELS, type Ticket } from "@kobo/sdk";
import { useEffect, useRef, useState } from "react";

interface CommandAction {
  id: string;
  label: string;
  hint: string;
  run: () => void;
}

interface CommandPaletteProps {
  open: boolean;
  tickets: Ticket[];
  onOpenChange: (open: boolean) => void;
  onSelectView: (view: ConsoleView) => void;
  onSelectTicket: (id: string) => void;
  onOpenComposer: () => void;
  onTriggerLoop: () => void;
  onRefresh: () => void;
  onToggleTheme: () => void;
}

export function CommandPalette({
  open,
  tickets,
  onOpenChange,
  onSelectView,
  onSelectTicket,
  onOpenComposer,
  onTriggerLoop,
  onRefresh,
  onToggleTheme,
}: CommandPaletteProps) {
  const [query, setQuery] = useState("");
  const inputRef = useRef<HTMLInputElement | null>(null);
  const q = query.trim().toLowerCase();

  useEffect(() => {
    if (open) {
      const id = window.setTimeout(() => inputRef.current?.focus(), 0);
      return () => window.clearTimeout(id);
    }
  }, [open]);

  const actions: CommandAction[] = [
    { id: "v-overview", label: "视图：项目总览", hint: "0", run: () => onSelectView("overview") },
    {
      id: "v-pipeline",
      label: "视图：工单与看板",
      hint: "1",
      run: () => onSelectView("pipeline"),
    },
    {
      id: "v-gates",
      label: "视图：待办",
      hint: "2",
      run: () => onSelectView("gates"),
    },
    {
      id: "v-gateway",
      label: "视图：智能体",
      hint: "3",
      run: () => onSelectView("gateway"),
    },
    {
      id: "v-incidents",
      label: "视图：运维",
      hint: "4",
      run: () => onSelectView("incidents"),
    },
    {
      id: "v-receipts",
      label: "视图：运行记录",
      hint: "5",
      run: () => onSelectView("receipts"),
    },
    { id: "a-new", label: "操作：新需求", hint: "C", run: onOpenComposer },
    { id: "a-loop", label: "操作：立即推进所有项目", hint: "运行", run: onTriggerLoop },
    { id: "a-refresh", label: "操作：刷新数据", hint: "R", run: onRefresh },
    { id: "a-theme", label: "操作：切换深色 / 浅色主题", hint: "T", run: onToggleTheme },
    ...tickets.map((t) => ({
      id: `t-${t.id}`,
      label: `工单 ${ticketRef(t)}：${plainTitle(t.title)}`,
      hint: STAGE_LABELS[t.stage],
      run: () => {
        onSelectView("pipeline");
        onSelectTicket(t.id);
      },
    })),
  ].filter((a) => !q || a.label.toLowerCase().includes(q));

  return (
    <Dialog
      open={open}
      onOpenChange={(next) => {
        if (!next) setQuery("");
        onOpenChange(next);
      }}
    >
      <DialogContent>
        <DialogTitle className="sr-only">Kobo 命令面板</DialogTitle>
        <DialogDescription className="sr-only">跳转到任意视图、工单或操作。</DialogDescription>
        <div className="flex items-center gap-2 border-b border-surface-border px-3.5 py-2.5">
          <input
            ref={inputRef}
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            placeholder="跳转到视图、工单或操作…"
            className="flex-1 bg-transparent text-[13px] text-foreground placeholder:text-muted-foreground focus:outline-none"
          />
          <kbd className="rounded border border-surface-border px-1.5 py-0.5 font-mono text-[10px] text-muted-foreground">
            ESC
          </kbd>
        </div>
        <div className="max-h-80 overflow-y-auto p-1.5">
          {actions.slice(0, 14).map((a) => (
            <button
              key={a.id}
              type="button"
              onClick={() => {
                onOpenChange(false);
                setQuery("");
                a.run();
              }}
              className="flex w-full cursor-pointer items-center justify-between rounded-lg px-2.5 py-1.5 text-left text-xs transition-colors hover:bg-surface-hover"
            >
              <span className="truncate">{a.label}</span>
              <span className="ml-2 shrink-0 font-mono text-[11px] text-muted-foreground">
                {a.hint}
              </span>
            </button>
          ))}
        </div>
      </DialogContent>
    </Dialog>
  );
}
