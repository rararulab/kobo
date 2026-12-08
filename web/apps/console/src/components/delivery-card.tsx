import { Section } from "@/components/ui/section";
import { deliveryChain, prHref } from "@/lib/console";
import { cn } from "@/lib/utils";
import type { Ticket } from "@kobo/sdk";
import { ChevronRight, ExternalLink, GitPullRequest } from "lucide-react";
import { Fragment } from "react";

/** The ticket's trail to production: 需求 → issue → 分支 → PR → 发布 → 部署. */
export function DeliveryCard({ ticket, slug }: { ticket: Ticket; slug?: string }) {
  const steps = deliveryChain(ticket, slug);
  return (
    <Section label="交付">
      <div className="flex flex-wrap items-center gap-x-1.5 gap-y-2 px-4 py-3 text-caption">
        {steps.map((s, i) => (
          <Fragment key={s.label}>
            {i > 0 ? <ChevronRight className="h-3 w-3 shrink-0 text-faint-foreground" /> : null}
            <span className="inline-flex min-w-0 items-center gap-1">
              <span className="text-muted-foreground">{s.label}</span>
              {s.value === null ? (
                <span className="text-faint-foreground">—</span>
              ) : s.href ? (
                <a
                  href={s.href}
                  target="_blank"
                  rel="noreferrer"
                  className="inline-flex items-center gap-0.5 font-mono text-[var(--brand)] hover:underline"
                >
                  {s.value}
                  <ExternalLink className="h-3 w-3 shrink-0" />
                </a>
              ) : (
                <span className="truncate font-mono text-foreground">{s.value}</span>
              )}
              {s.note ? <span className="text-faint-foreground">{s.note}</span> : null}
            </span>
          </Fragment>
        ))}
      </div>
    </Section>
  );
}

/** A small "PR #N" link for list rows; nothing when the ticket has no PR yet. */
export function PrChip({
  ticket,
  slug,
  className,
}: { ticket: Ticket; slug?: string; className?: string }) {
  const href = prHref(ticket, slug);
  if (!href) return null;
  return (
    <a
      href={href}
      target="_blank"
      rel="noreferrer"
      title="在 GitHub 打开 PR"
      className={cn(
        "touch inline-flex shrink-0 items-center gap-1 font-mono text-caption text-[var(--brand)] hover:underline",
        className,
      )}
    >
      <GitPullRequest className="h-3 w-3" />#{ticket.pr_number || href.split("/").pop()}
    </a>
  );
}
