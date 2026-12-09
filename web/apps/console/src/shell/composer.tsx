import { IntakeJobRow } from "@/components/intake-jobs";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogDescription, DialogTitle } from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { cn } from "@/lib/utils";
import type { IntakeJob, KoboClient, Project, TicketKind } from "@kobo/sdk";
import { useState } from "react";

interface ComposerProps {
  open: boolean;
  client: KoboClient;
  projects: Project[];
  intakeJobs: IntakeJob[];
  defaultProject: string;
  onOpenChange: (open: boolean) => void;
  onSuccess: (message: string) => void;
  onOpenTicket: (ticketId: string) => void;
}

const select = "h-8 rounded-md border border-input bg-background px-2 text-label text-foreground";

/** "New request": say what you want in plain words. By default the planner turns it into issues;
 *  "One issue" files exactly what you wrote. The first line is the title. */
export function Composer({
  open,
  client,
  projects,
  intakeJobs,
  defaultProject,
  onOpenChange,
  onSuccess,
  onOpenTicket,
}: ComposerProps) {
  const [mode, setMode] = useState<"plan" | "issue">("plan");
  const [projectId, setProjectId] = useState(defaultProject || projects[0]?.id || "META");
  const [text, setText] = useState("");
  const [kind, setKind] = useState<TicketKind>("feature");
  const [priority, setPriority] = useState(2);
  const [deps, setDeps] = useState("");
  const [submitting, setSubmitting] = useState(false);
  const [errMsg, setErrMsg] = useState("");

  const [firstLine = "", ...rest] = text.trim().split("\n");
  const title = firstLine.trim();
  const body = rest.join("\n").trim();

  async function submit() {
    if (!title || submitting) return;
    setSubmitting(true);
    setErrMsg("");
    try {
      if (mode === "plan") {
        const job = await client.submitIntake({ project_id: projectId, requirement: text.trim() });
        onSuccess(`Kobo 正在规划（需求 #${job.job_id}）`);
      } else {
        const res = await client.createTicket({
          project_id: projectId,
          title,
          brief: body || title,
          kind,
          priority,
          blocked_by: parseTicketIds(deps),
        });
        onSuccess(`已创建 ${res.id}`);
      }
      setText("");
      setDeps("");
      onOpenChange(false);
    } catch (err) {
      setErrMsg(err instanceof Error ? err.message : "提交失败");
    } finally {
      setSubmitting(false);
    }
  }

  const recent = intakeJobs.filter((j) => j.project_id === projectId).slice(0, 3);

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="top-[14%] w-[min(680px,94vw)] rounded-2xl p-0">
        <div className="flex items-center justify-between gap-3 border-b border-border px-5 py-3.5">
          <DialogTitle className="text-body font-semibold">新需求</DialogTitle>
          <select
            aria-label="项目"
            value={projectId}
            onChange={(e) => setProjectId(e.target.value)}
            className={select}
          >
            {projects.map((p) => (
              <option key={p.id} value={p.id}>
                {p.name}
              </option>
            ))}
          </select>
        </div>
        <DialogDescription className="sr-only">描述 Kobo 要开发或修复的内容。</DialogDescription>

        <div className="flex flex-col gap-3 px-5 py-4">
          <textarea
            // biome-ignore lint/a11y/noAutofocus: the dialog exists to type into this field
            autoFocus
            aria-label="要 Kobo 做什么？"
            value={text}
            onChange={(e) => setText(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) void submit();
            }}
            placeholder={
              "要 Kobo 做什么？第一行是标题。\n\n在下面补充背景、验收标准和链接（支持 Markdown）。"
            }
            rows={8}
            maxLength={60_000} // under the API's 256 KB body limit, at 3 bytes a character
            className="w-full resize-y rounded-lg border border-input bg-background px-3 py-2.5 text-body leading-relaxed placeholder:text-muted-foreground focus:outline-none focus:ring-2 focus:ring-ring"
          />

          <div className="flex flex-wrap items-center gap-2">
            <div className="flex rounded-lg bg-[var(--seg-track)] p-0.5">
              {(
                [
                  ["plan", "让 Kobo 规划"],
                  ["issue", "单个工单"],
                ] as const
              ).map(([m, label]) => (
                <button
                  key={m}
                  type="button"
                  onClick={() => setMode(m)}
                  className={cn(
                    "rounded-md px-3 py-1 text-label",
                    mode === m
                      ? "bg-[var(--seg-active)] text-foreground shadow-sm"
                      : "text-muted-foreground hover:text-foreground",
                  )}
                >
                  {label}
                </button>
              ))}
            </div>
            {mode === "issue" ? (
              <>
                <select
                  aria-label="类型"
                  value={kind}
                  onChange={(e) => setKind(e.target.value as TicketKind)}
                  className={select}
                >
                  <option value="feature">功能</option>
                  <option value="bug">缺陷</option>
                  <option value="research">调研</option>
                  <option value="incident">事故</option>
                </select>
                <select
                  aria-label="优先级"
                  value={priority}
                  onChange={(e) => setPriority(Number(e.target.value))}
                  className={select}
                >
                  <option value={0}>紧急</option>
                  <option value={1}>高</option>
                  <option value={2}>普通</option>
                  <option value={3}>低</option>
                </select>
                <Input
                  aria-label="依赖"
                  value={deps}
                  onChange={(e) => setDeps(e.target.value)}
                  placeholder="依赖：META-T12"
                  className="h-8 w-36 bg-background text-label"
                />
              </>
            ) : (
              <span className="text-caption text-muted-foreground">
                Kobo 会把它拆成工单并排队执行。
              </span>
            )}
          </div>
          {errMsg ? <p className="text-label text-[var(--state-danger)]">{errMsg}</p> : null}
        </div>

        <div className="flex items-center justify-between gap-3 border-t border-border px-5 py-3">
          <span className="text-caption text-muted-foreground">⌘↵ 提交 · Esc 关闭</span>
          <div className="flex gap-2">
            <Button variant="ghost" onClick={() => onOpenChange(false)}>
              取消
            </Button>
            <Button onClick={() => void submit()} disabled={submitting || !title}>
              {submitting ? "发送中…" : mode === "plan" ? "交给 Kobo" : "创建工单"}
            </Button>
          </div>
        </div>

        {mode === "plan" && recent.length > 0 ? (
          <div aria-label="最近的需求" className="border-t border-border px-1 py-1">
            {recent.map((j) => (
              <IntakeJobRow
                key={j.id}
                job={j}
                onOpenTicket={(id) => {
                  onOpenChange(false);
                  onOpenTicket(id);
                }}
              />
            ))}
          </div>
        ) : null}
      </DialogContent>
    </Dialog>
  );
}

/** "META-T1, META-T2  META-T3" -> ["META-T1", "META-T2", "META-T3"] */
export function parseTicketIds(raw: string): string[] {
  return raw
    .split(/[\s,]+/)
    .map((s) => s.trim())
    .filter(Boolean);
}
