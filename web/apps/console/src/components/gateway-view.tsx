import { AgentAvatar } from "@/components/status-glyphs";
import { Section } from "@/components/ui/section";
import { cn } from "@/lib/utils";
import {
  AGENT_ALERT_LABEL,
  type GatewaySnapshot,
  type UsageRecord,
  formatDuration,
  isProfileCoolingDown,
  selectAgentAlerts,
} from "@kobo/sdk";

interface GatewayViewProps {
  gateway?: GatewaySnapshot;
  usage: UsageRecord[];
}

const TONE = {
  live: "bg-[var(--state-live)]",
  warn: "bg-[var(--state-warn)]",
  danger: "bg-[var(--state-danger)]",
  off: "bg-faint-foreground",
} as const;

/** Agents as one list (status in plain words, the fix inline), then routing groups, then recent calls. */
export function GatewayView({ gateway, usage }: GatewayViewProps) {
  const now = Math.floor(Date.now() / 1000);
  const profiles = gateway?.profiles ?? [];
  const groups = gateway?.groups ?? [];
  const recentUsage = usage.slice(-30).reverse();
  const alertById = new Map(
    (gateway ? selectAgentAlerts(gateway, now) : []).map((a) => [a.profile_id, a]),
  );

  return (
    <div className="flex flex-col gap-8">
      <Section label="Agents" count={profiles.length}>
        {profiles.map((p) => {
          const alert = p.enabled ? alertById.get(p.id) : undefined;
          const cooling = isProfileCoolingDown(p, now);
          const calls = usage.filter((u) => u.profile_id === p.id);
          const passed = calls.filter((u) => u.passed).length;
          const memberOf = groups.filter((g) => g.members.includes(p.id)).map((g) => g.name);
          const [tone, status] = !p.enabled
            ? (["off", "Off"] as const)
            : alert
              ? ([
                  alert.category === "quota" ? "warn" : "danger",
                  AGENT_ALERT_LABEL[alert.category],
                ] as const)
              : cooling
                ? (["warn", `Cooling down ${p.cooldown_until - now}s`] as const)
                : (["live", "Ready"] as const);
          return (
            <div key={p.id} className="flex items-center gap-3.5 px-4 py-3">
              <AgentAvatar name={p.id} kind={p.kind} size="md" />
              <div className="min-w-0 flex-1">
                <div className="truncate text-body text-foreground">{p.id}</div>
                <div className="flex items-center gap-1.5 text-caption text-muted-foreground">
                  <span className={cn("h-1.5 w-1.5 shrink-0 rounded-full", TONE[tone])} />
                  <span className="shrink-0">{status}</span>
                  <span className="truncate" title={alert?.detail}>
                    · {alert?.fix || `${p.kind} · ${p.model || "default model"}`}
                  </span>
                </div>
              </div>
              {memberOf.length > 0 ? (
                <span className="hidden text-label text-muted-foreground md:inline">
                  {memberOf.join(" · ")}
                </span>
              ) : null}
              <span className="w-20 shrink-0 text-right text-label tabular-nums text-muted-foreground">
                {calls.length > 0 ? `${passed}/${calls.length} ok` : "idle"}
              </span>
            </div>
          );
        })}
      </Section>

      <Section
        label="Routing groups"
        count={groups.length}
        aside="tried in order until one answers"
      >
        {groups.length === 0 ? (
          <div className="px-4 py-6 text-center text-label text-muted-foreground">
            No routing groups configured.
          </div>
        ) : (
          groups.map((g) => (
            <div key={g.name} className="flex flex-wrap items-baseline gap-x-3 gap-y-1 px-4 py-3">
              <span className="text-body text-foreground">{g.name}</span>
              <span className="text-label text-muted-foreground">{g.members.join(" → ")}</span>
            </div>
          ))
        )}
      </Section>

      <Section label="Recent calls" count={recentUsage.length}>
        {recentUsage.length === 0 ? (
          <div className="px-4 py-6 text-center text-label text-muted-foreground">
            No agent calls recorded yet.
          </div>
        ) : (
          recentUsage.map((u) => (
            <div
              key={`${u.timestamp}-${u.run_id}-${u.attempt}`}
              className="flex items-center gap-3 px-4 py-2.5 text-label"
            >
              <span
                className={cn(
                  "h-1.5 w-1.5 shrink-0 rounded-full",
                  u.passed ? TONE.live : u.rate_limited ? TONE.warn : TONE.danger,
                )}
              />
              <span className="w-36 shrink-0 truncate text-foreground">{u.profile_id}</span>
              <span className="min-w-0 flex-1 truncate font-mono text-caption text-muted-foreground">
                {u.run_id}
              </span>
              <span className="hidden w-28 text-muted-foreground sm:inline">
                {u.passed ? "passed" : u.rate_limited ? "rate limited" : `exit ${u.exit_code}`}
              </span>
              <span className="w-16 text-right tabular-nums text-muted-foreground">
                {formatDuration(u.duration_ms)}
              </span>
              <span className="hidden w-16 text-right tabular-nums text-faint-foreground md:inline">
                {u.timestamp
                  ? new Date(u.timestamp * 1000).toLocaleTimeString([], {
                      hour12: false,
                      hour: "2-digit",
                      minute: "2-digit",
                    })
                  : ""}
              </span>
            </div>
          ))
        )}
      </Section>
    </div>
  );
}
