import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import type { IntakeJob, KoboClient, Project, TicketKind } from "@kobo/sdk";
import { useEffect, useRef, useState } from "react";

interface ComposerBarProps {
  client: KoboClient;
  projects: Project[];
  intakeJobs: IntakeJob[];
  onClose: () => void;
  onSuccess: (message: string) => void;
}

export function ComposerBar({
  client,
  projects,
  intakeJobs,
  onClose,
  onSuccess,
}: ComposerBarProps) {
  const [mode, setMode] = useState<"ticket" | "intake">("ticket");
  const [projectId, setProjectId] = useState(projects[0]?.id ?? "META");
  const [kind, setKind] = useState<TicketKind>("feature");
  const [priority, setPriority] = useState(2);
  const [title, setTitle] = useState("");
  const [brief, setBrief] = useState("");
  const [deps, setDeps] = useState("");
  const [submitting, setSubmitting] = useState(false);
  const [errMsg, setErrMsg] = useState("");
  const titleRef = useRef<HTMLInputElement | null>(null);

  useEffect(() => {
    titleRef.current?.focus();
  }, []);

  async function handleSubmit() {
    const trimmed = title.trim();
    if (!trimmed) return;
    setSubmitting(true);
    setErrMsg("");
    try {
      if (mode === "intake") {
        const requirement = brief.trim() ? `${trimmed}\n\n${brief.trim()}` : trimmed;
        const job = await client.submitIntake({ project_id: projectId, requirement });
        onSuccess(`Planner job #${job.job_id} queued; it runs as soon as an agent is free`);
      } else {
        const res = await client.createTicket({
          project_id: projectId,
          title: trimmed,
          brief: brief.trim() || trimmed,
          kind,
          priority,
          blocked_by: parseTicketIds(deps),
        });
        onSuccess(`Created ${res.id}`);
      }
      setTitle("");
      setBrief("");
      setDeps("");
      onClose();
    } catch (err) {
      setErrMsg(err instanceof Error ? err.message : "Submission failed");
    } finally {
      setSubmitting(false);
    }
  }

  return (
    <section
      aria-label="Create ticket or ask planner"
      className="flex flex-col gap-2 border-b border-border bg-card px-4 py-2.5"
    >
      <div className="flex flex-wrap items-center gap-2">
        <select
          aria-label="Submission mode"
          value={mode}
          onChange={(e) => setMode(e.target.value as "ticket" | "intake")}
          className="h-7 rounded-md border border-input bg-background px-2 text-xs"
        >
          <option value="ticket">Create Ticket</option>
          <option value="intake">Ask Planner (AI Decompose)</option>
        </select>

        <select
          aria-label="Project"
          value={projectId}
          onChange={(e) => setProjectId(e.target.value)}
          className="h-7 rounded-md border border-input bg-background px-2 text-xs"
        >
          {projects.length === 0 ? (
            <option value="META">META</option>
          ) : (
            projects.map((p) => (
              <option key={p.id} value={p.id}>
                {p.id} — {p.name}
              </option>
            ))
          )}
        </select>

        {mode === "ticket" ? (
          <>
            <select
              aria-label="Ticket kind"
              value={kind}
              onChange={(e) => setKind(e.target.value as TicketKind)}
              className="h-7 rounded-md border border-input bg-background px-2 text-xs"
            >
              <option value="feature">feature</option>
              <option value="bug">bug</option>
              <option value="research">research</option>
              <option value="incident">incident</option>
            </select>
            <select
              aria-label="Priority"
              value={priority}
              onChange={(e) => setPriority(Number(e.target.value))}
              className="h-7 rounded-md border border-input bg-background px-2 text-xs"
            >
              <option value={0}>P0 Urgent</option>
              <option value={1}>P1 High</option>
              <option value={2}>P2 Normal</option>
              <option value={3}>P3 Low</option>
            </select>
          </>
        ) : null}
      </div>

      <textarea
        aria-label="Details"
        value={brief}
        onChange={(e) => setBrief(e.target.value)}
        placeholder="Details, acceptance criteria, links (optional, Markdown)"
        rows={3}
        className="w-full resize-y rounded-md border border-input bg-background px-2 py-1.5 text-xs"
      />
      {mode === "ticket" ? (
        <Input
          aria-label="Depends on"
          value={deps}
          onChange={(e) => setDeps(e.target.value)}
          placeholder="Depends on (optional): META-T12, META-T13"
          className="h-7 bg-background text-xs"
        />
      ) : null}

      <div className="flex items-center gap-2">
        <Input
          ref={titleRef}
          value={title}
          onChange={(e) => setTitle(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === "Enter") void handleSubmit();
            if (e.key === "Escape") onClose();
          }}
          placeholder="Ticket title, or the requirement for the planner…"
          className="flex-1 bg-background"
        />
        <Button onClick={() => void handleSubmit()} disabled={submitting || !title.trim()}>
          {submitting ? "Submitting…" : mode === "intake" ? "Ask Kobo" : "Create ticket"}
        </Button>
        <Button variant="ghost" onClick={onClose}>
          Cancel
        </Button>
      </div>
      {errMsg ? <p className="text-xs text-[var(--state-danger)]">{errMsg}</p> : null}
      {mode === "intake" && intakeJobs.length > 0 ? (
        <ul
          aria-label="Recent planner requests"
          className="flex flex-col gap-0.5 text-xs text-muted-foreground"
        >
          {intakeJobs.slice(0, 3).map((j) => (
            <li key={j.id} className="truncate">
              #{j.id} <span className="font-mono">{j.status}</span>
              {j.result ? ` → ${j.result}` : ""} · {j.requirement.split("\n")[0]}
            </li>
          ))}
        </ul>
      ) : null}
    </section>
  );
}

/** "META-T1, META-T2  META-T3" -> ["META-T1", "META-T2", "META-T3"] */
export function parseTicketIds(raw: string): string[] {
  return raw
    .split(/[\s,]+/)
    .map((s) => s.trim())
    .filter(Boolean);
}
