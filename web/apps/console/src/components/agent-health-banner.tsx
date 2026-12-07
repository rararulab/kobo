import type { AgentAlert } from "@kobo/sdk";

interface AgentHealthBannerProps {
  alerts: AgentAlert[];
  /** Enabled profiles in total; when every one is alerting, nothing can run. */
  enabledCount: number;
  nodeName: string;
}

/** Agents that need a human on the node (expired login, missing CLI) or are out of quota. */
export function AgentHealthBanner({ alerts, enabledCount, nodeName }: AgentHealthBannerProps) {
  if (alerts.length === 0) return null;
  const allDown = alerts.length >= enabledCount;
  return (
    <div
      role="alert"
      className={`mx-4 mt-3 rounded-lg border px-3 py-2 text-xs ${
        allDown
          ? "border-[var(--state-danger)] text-[var(--state-danger)]"
          : "border-[var(--state-warn)] text-[var(--state-warn)]"
      }`}
    >
      <p className="font-medium">
        {allDown
          ? `No agent can run on ${nodeName}: the factory is stalled until one is fixed`
          : `${alerts.length} of ${enabledCount} agents unavailable on ${nodeName}`}
      </p>
      <ul className="mt-1 flex flex-col gap-0.5 text-muted-foreground">
        {alerts.map((a) => (
          <li key={a.profile_id}>
            <span className="font-mono">{a.profile_id}</span> · {a.category}
            {a.fix ? ` · fix: ${a.fix}` : ""}
            {a.retry_at ? ` · retries ${new Date(a.retry_at * 1000).toLocaleString()}` : ""}
            <span className="block truncate opacity-70">{a.detail}</span>
          </li>
        ))}
      </ul>
    </div>
  );
}
