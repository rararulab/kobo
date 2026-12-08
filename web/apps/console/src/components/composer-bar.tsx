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
        onSuccess(`Kobo is planning it (request #${job.job_id})`);
      } else {
        const res = await client.createTicket({
          project_id: projectId,
          title,
          brief: body || title,
          kind,
          priority,
          blocked_by: parseTicketIds(deps),
        });
        onSuccess(`Created ${res.id}`);
      }
      setText("");
      setDeps("");
      onOpenChange(false);
    } catch (err) {
      setErrMsg(err instanceof Error ? err.message : "Submission failed");
    } finally {
      setSubmitting(false);
    }
  }

  const recent = intakeJobs.filter((j) => j.project_id === projectId).slice(0, 3);

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="top-[14%] w-[min(680px,94vw)] rounded-2xl p-0">
        <div className="flex items-center justify-between gap-3 border-b border-border px-5 py-3.5">
          <DialogTitle className="text-body font-semibold">New request</DialogTitle>
          <select
            aria-label="Project"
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
        <DialogDescription className="sr-only">
          Describe what Kobo should build or fix.
        </DialogDescription>

        <div className="flex flex-col gap-3 px-5 py-4">
          <textarea
            // biome-ignore lint/a11y/noAutofocus: the dialog exists to type into this field
            autoFocus
            aria-label="What should Kobo do?"
            value={text}
            onChange={(e) => setText(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) void submit();
            }}
            placeholder={
              "What should Kobo do? The first line is the title.\n\nAdd context, acceptance criteria and links below (Markdown)."
            }
            rows={8}
            className="w-full resize-y rounded-lg border border-input bg-background px-3 py-2.5 text-body leading-relaxed placeholder:text-muted-foreground focus:outline-none focus:ring-2 focus:ring-ring"
          />

          <div className="flex flex-wrap items-center gap-2">
            <div className="flex rounded-lg bg-[var(--seg-track)] p-0.5">
              {(
                [
                  ["plan", "Let Kobo plan it"],
                  ["issue", "One issue"],
                ] as const
              ).map(([m, label]) => (
                <button
                  key={m}
                  type="button"
                  onClick={() => setMode(m)}
                  className={cn(
                    "rounded-md px-3 py-1 text-label",
                    mode === m
                      ? "bg-surface text-foreground shadow-sm"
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
                  aria-label="Kind"
                  value={kind}
                  onChange={(e) => setKind(e.target.value as TicketKind)}
                  className={select}
                >
                  <option value="feature">Feature</option>
                  <option value="bug">Bug</option>
                  <option value="research">Research</option>
                  <option value="incident">Incident</option>
                </select>
                <select
                  aria-label="Priority"
                  value={priority}
                  onChange={(e) => setPriority(Number(e.target.value))}
                  className={select}
                >
                  <option value={0}>Urgent</option>
                  <option value={1}>High</option>
                  <option value={2}>Normal</option>
                  <option value={3}>Low</option>
                </select>
                <Input
                  aria-label="Depends on"
                  value={deps}
                  onChange={(e) => setDeps(e.target.value)}
                  placeholder="After: META-T12"
                  className="h-8 w-36 bg-background text-label"
                />
              </>
            ) : (
              <span className="text-caption text-muted-foreground">
                The planner splits it into issues and queues them.
              </span>
            )}
          </div>
          {errMsg ? <p className="text-label text-[var(--state-danger)]">{errMsg}</p> : null}
        </div>

        <div className="flex items-center justify-between gap-3 border-t border-border px-5 py-3">
          <span className="text-caption text-muted-foreground">⌘↵ to submit · Esc to close</span>
          <div className="flex gap-2">
            <Button variant="ghost" onClick={() => onOpenChange(false)}>
              Cancel
            </Button>
            <Button onClick={() => void submit()} disabled={submitting || !title}>
              {submitting ? "Sending…" : mode === "plan" ? "Send to Kobo" : "Create issue"}
            </Button>
          </div>
        </div>

        {mode === "plan" && recent.length > 0 ? (
          <ul
            aria-label="Recent requests"
            className="flex flex-col gap-1 border-t border-border px-5 py-3 text-caption text-muted-foreground"
          >
            {recent.map((j) => (
              <li key={j.id} className="flex gap-2 truncate">
                <span className="shrink-0 font-mono">{j.status}</span>
                <span className="truncate">
                  {j.requirement.split("\n")[0]}
                  {j.result ? ` → ${j.result}` : ""}
                </span>
              </li>
            ))}
          </ul>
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
