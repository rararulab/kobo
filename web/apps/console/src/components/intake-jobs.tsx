import { Badge } from "@/components/ui/badge";
import { INTAKE_STATUS_LABEL, formatEventTime, intakeTicketIds } from "@/lib/console";
import type { IntakeJob } from "@kobo/sdk";

const STATUS_VARIANT = {
  pending: "default",
  running: "active",
  done: "live",
  failed: "danger",
} as const;

/** One planner request: its status, the first line of what was asked, and the tickets it made. */
export function IntakeJobRow({
  job,
  onOpenTicket,
}: {
  job: IntakeJob;
  onOpenTicket: (ticketId: string) => void;
}) {
  const ids = intakeTicketIds(job);
  return (
    <div className="flex min-w-0 items-center gap-2.5 px-4 py-2.5 text-label">
      <Badge
        variant={STATUS_VARIANT[job.status] ?? "default"}
        className="shrink-0"
        title={job.status === "failed" ? job.result : undefined}
      >
        {INTAKE_STATUS_LABEL[job.status] ?? job.status}
      </Badge>
      <span className="min-w-0 flex-1 truncate text-foreground">
        {job.requirement.split("\n")[0]}
      </span>
      {ids.length > 0 ? (
        <span className="flex shrink-0 flex-wrap justify-end gap-1.5">
          {ids.map((id) => (
            <button
              key={id}
              type="button"
              onClick={() => onOpenTicket(id)}
              className="cursor-pointer font-mono text-caption text-[var(--brand)] hover:underline"
            >
              {id}
            </button>
          ))}
        </span>
      ) : null}
      <span className="hidden shrink-0 font-mono text-caption text-faint-foreground sm:inline">
        {formatEventTime(job.created_at)}
      </span>
    </div>
  );
}
