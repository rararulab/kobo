import { IntakeJobRow } from "@/components/intake-jobs";
import { Section } from "@/components/ui/section";
import { TicketBoard } from "@/pages/issues/ticket-board";
import { TicketList } from "@/pages/issues/ticket-list";
import type { IssueLayoutMode } from "@/shell/page-head";
import type {
  ActiveRunRecord,
  IntakeJob,
  ParsedRunRecord,
  Project,
  Ticket,
  UsageRecord,
} from "@kobo/sdk";

interface IssuesPageProps {
  layoutMode: IssueLayoutMode;
  tickets: Ticket[];
  projects: Project[];
  /** The newest planner requests, so a request can be followed to the tickets it became. */
  intakeJobs: IntakeJob[];
  usage: UsageRecord[];
  runs: ParsedRunRecord[];
  activeRuns: ActiveRunRecord[];
  selectedTicketId: string;
  onOpenTicket: (id: string) => void;
}

/** Recent requests, then every ticket as a list or a board. */
export function IssuesPage(p: IssuesPageProps) {
  return (
    <>
      {p.intakeJobs.length > 0 ? (
        <div className="mb-6">
          <Section label="需求" count={p.intakeJobs.length}>
            {p.intakeJobs.map((j) => (
              <IntakeJobRow key={j.id} job={j} onOpenTicket={p.onOpenTicket} />
            ))}
          </Section>
        </div>
      ) : null}
      {p.layoutMode === "board" ? (
        <TicketBoard
          tickets={p.tickets}
          projects={p.projects}
          usage={p.usage}
          runs={p.runs}
          activeRuns={p.activeRuns}
          selectedTicketId={p.selectedTicketId}
          onSelectTicket={p.onOpenTicket}
        />
      ) : (
        <TicketList
          tickets={p.tickets}
          projects={p.projects}
          usage={p.usage}
          selectedTicketId={p.selectedTicketId}
          onSelectTicket={p.onOpenTicket}
        />
      )}
    </>
  );
}
