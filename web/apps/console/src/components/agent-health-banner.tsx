import { AGENT_ALERT_LABEL, type AgentAlert } from "@kobo/sdk";
import { ChevronDown } from "lucide-react";
import { useState } from "react";

interface AgentHealthBannerProps {
  alerts: AgentAlert[];
  /** Enabled profiles in total; when every one is alerting, nothing can run. */
  enabledCount: number;
  nodeName: string;
}

/** One line naming the agents that cannot run; details (fix, retry time) expand on demand. */
export function AgentHealthBanner({ alerts, enabledCount, nodeName }: AgentHealthBannerProps) {
  const [open, setOpen] = useState(false);
  if (alerts.length === 0) return null;
  const allDown = alerts.length >= enabledCount;
  const tone = allDown ? "var(--state-danger)" : "var(--state-warn)";
  return (
    <div
      role="alert"
      className="mx-3 mb-6 rounded-xl border border-surface-border bg-surface px-4 py-2.5 text-label shadow-[var(--surface-shadow)] sm:mx-6"
    >
      <button
        type="button"
        onClick={() => setOpen((v) => !v)}
        aria-expanded={open}
        className="flex w-full cursor-pointer items-center gap-2 text-left"
      >
        <span className="h-1.5 w-1.5 shrink-0 rounded-full" style={{ background: tone }} />
        <span className="shrink-0 font-medium text-foreground">
          {allDown
            ? `No agent can run on ${nodeName}`
            : `${alerts.length}/${enabledCount} agents unavailable on ${nodeName}`}
        </span>
        <span className="hidden truncate text-muted-foreground sm:inline">
          {alerts.map((a) => `${a.profile_id}: ${AGENT_ALERT_LABEL[a.category]}`).join(" · ")}
        </span>
        <ChevronDown
          className={`ml-auto h-3.5 w-3.5 shrink-0 text-muted-foreground transition-transform ${open ? "rotate-180" : ""}`}
        />
      </button>
      {open ? (
        <ul className="mt-2 flex flex-col gap-1.5 border-t border-border pt-2 text-caption text-muted-foreground">
          {alerts.map((a) => (
            <li key={a.profile_id}>
              <span className="font-mono text-foreground">{a.profile_id}</span> ·{" "}
              {AGENT_ALERT_LABEL[a.category]}
              {a.fix ? ` · fix: ${a.fix}` : ""}
              {a.retry_at ? ` · retries ${new Date(a.retry_at * 1000).toLocaleString()}` : ""}
              <span className="block truncate opacity-70">{a.detail}</span>
            </li>
          ))}
        </ul>
      ) : null}
    </div>
  );
}
