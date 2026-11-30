import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import type { KoboClient, Project, TicketKind } from "@kobo/sdk";
import { useEffect, useRef, useState } from "react";

interface ComposerBarProps {
  client: KoboClient;
  projects: Project[];
  onClose: () => void;
  onSuccess: (message: string) => void;
}

export function ComposerBar({ client, projects, onClose, onSuccess }: ComposerBarProps) {
  const [mode, setMode] = useState<"ticket" | "intake">("ticket");
  const [projectId, setProjectId] = useState(projects[0]?.id ?? "META");
  const [kind, setKind] = useState<TicketKind>("feature");
  const [priority, setPriority] = useState(2);
  const [title, setTitle] = useState("");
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
        await client.submitIntake({ project_id: projectId, requirement: trimmed });
        onSuccess("Requirement decomposed into tickets");
      } else {
        await client.createTicket({
          project_id: projectId,
          title: trimmed,
          brief: trimmed,
          kind,
          priority,
        });
        onSuccess("Ticket created");
      }
      setTitle("");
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

      <div className="flex items-center gap-2">
        <Input
          ref={titleRef}
          value={title}
          onChange={(e) => setTitle(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === "Enter") void handleSubmit();
            if (e.key === "Escape") onClose();
          }}
          placeholder="Ticket title or natural-language requirement for Kobo…"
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
    </section>
  );
}
