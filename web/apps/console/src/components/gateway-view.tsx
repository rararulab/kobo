import { AgentAvatar } from "@/components/status-glyphs";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import {
  AGENT_ALERT_LABEL,
  type GatewaySnapshot,
  type NodeSummary,
  type SelfUpgradeState,
  type UsageRecord,
  formatDuration,
  isProfileCoolingDown,
  selectAgentAlerts,
  shortSha,
} from "@kobo/sdk";
import { Cpu, Loader2, Play, Route } from "lucide-react";

interface GatewayViewProps {
  node?: NodeSummary;
  gateway?: GatewaySnapshot;
  selfUpgrade?: SelfUpgradeState;
  usage: UsageRecord[];
  loopTriggering: boolean;
  onTriggerLoop: () => void;
}

export function GatewayView({
  node,
  gateway,
  selfUpgrade,
  usage,
  loopTriggering,
  onTriggerLoop,
}: GatewayViewProps) {
  const now = Math.floor(Date.now() / 1000);
  const profiles = gateway?.profiles ?? [];
  const groups = gateway?.groups ?? [];
  const recentUsage = usage.slice(-30).reverse();
  const alertById = new Map(
    (gateway ? selectAgentAlerts(gateway, now) : []).map((a) => [a.profile_id, a]),
  );

  const groupMap = new Map<string, string[]>();
  for (const g of groups) {
    for (const m of g.members) {
      const existing = groupMap.get(m) ?? [];
      existing.push(g.name);
      groupMap.set(m, existing);
    }
  }

  return (
    <div className="flex flex-col gap-6 p-5">
      <section aria-label="Compute runtimes">
        <div className="mb-3 flex items-center justify-between">
          <div>
            <h2 className="text-sm font-semibold text-foreground">Compute Runtimes</h2>
            <p className="text-xs text-muted-foreground">
              Live daemon nodes executing isolated agent sandboxes and verification loops
            </p>
          </div>
          <Button size="sm" variant="secondary" disabled={loopTriggering} onClick={onTriggerLoop}>
            {loopTriggering ? (
              <Loader2 className="h-3.5 w-3.5 animate-spin" />
            ) : (
              <Play className="h-3.5 w-3.5 text-[var(--state-live)]" />
            )}
            Run Loop Now
          </Button>
        </div>

        <div className="grid gap-3 md:grid-cols-2">
          <div className="rounded-xl border-[0.5px] border-surface-border bg-surface p-4 shadow-[var(--surface-shadow)]">
            <div className="flex items-start justify-between gap-3">
              <div className="flex items-center gap-2.5">
                <span className="grid h-9 w-9 place-items-center rounded-lg bg-muted/70">
                  <Cpu className="h-4 w-4 text-foreground" />
                </span>
                <div>
                  <div className="flex items-center gap-2">
                    <span className="font-mono text-[13px] font-semibold text-foreground">
                      {node?.name || "local-rara"}
                    </span>
                    <Badge variant="live">Online</Badge>
                  </div>
                  <div className="font-mono text-[11px] text-muted-foreground">
                    State: {node?.state_dir || ".factory"} ·{" "}
                    {node?.timestamp
                      ? new Date(node.timestamp * 1000).toLocaleTimeString([], { hour12: false })
                      : "Live"}
                  </div>
                </div>
              </div>
              {selfUpgrade ? (
                <Badge variant={selfUpgrade.frozen ? "danger" : "accent"}>
                  {selfUpgrade.frozen
                    ? "Canary Frozen"
                    : `Canary ${shortSha(selfUpgrade.last_good_sha)}`}
                </Badge>
              ) : null}
            </div>
          </div>

          <div className="rounded-xl border-[0.5px] border-surface-border bg-surface p-4 shadow-[var(--surface-shadow)]">
            <div className="flex items-center gap-2 text-caption font-medium text-muted-foreground">
              <Route className="h-3.5 w-3.5 text-foreground" />
              Routing Groups ({groups.length})
            </div>
            <div className="mt-2.5 flex flex-wrap gap-2">
              {groups.length === 0 ? (
                <span className="text-xs text-faint-foreground">No routing groups configured</span>
              ) : (
                groups.map((g) => (
                  <div
                    key={g.name}
                    className="flex items-center gap-1.5 rounded-lg border border-surface-border bg-surface-raised px-2.5 py-1 text-xs"
                  >
                    <span className="font-mono font-semibold text-foreground">{g.name}</span>
                    <span className="text-faint-foreground">·</span>
                    <span className="font-mono text-[11px] text-muted-foreground">
                      {g.members.join(" → ")}
                    </span>
                  </div>
                ))
              )}
            </div>
          </div>
        </div>
      </section>

      <section aria-label="AI Teammates">
        <div className="mb-3">
          <h2 className="text-sm font-semibold text-foreground">
            AI Teammates ({profiles.length})
          </h2>
          <p className="text-xs text-muted-foreground">
            Configured coding & review agent identities routed across sandbox lanes
          </p>
        </div>

        <div className="grid gap-3 sm:grid-cols-2 xl:grid-cols-3">
          {profiles.map((p) => {
            const cooling = isProfileCoolingDown(p, now);
            const alert = p.enabled ? alertById.get(p.id) : undefined;
            const memberGroups = groupMap.get(p.id) ?? [];
            const calls = usage.filter((u) => u.profile_id === p.id);
            const passed = calls.filter((u) => u.passed).length;

            return (
              <div
                key={p.id}
                className="flex flex-col gap-3 rounded-xl border-[0.5px] border-surface-border bg-surface p-4 shadow-[var(--surface-shadow)] transition-colors duration-150 hover:border-foreground/15"
              >
                <div className="flex items-start justify-between gap-2">
                  <div className="flex items-center gap-2.5">
                    <AgentAvatar name={p.id} kind={p.kind} size="md" />
                    <div className="min-w-0">
                      <div className="truncate font-mono text-[13px] font-semibold text-foreground">
                        {p.id}
                      </div>
                      <div className="truncate font-mono text-[11px] text-muted-foreground">
                        {p.kind} · {p.model || "default"}
                      </div>
                    </div>
                  </div>
                  <Badge
                    variant={
                      !p.enabled
                        ? "danger"
                        : alert
                          ? alert.category === "quota"
                            ? "warn"
                            : "danger"
                          : cooling
                            ? "warn"
                            : "live"
                    }
                  >
                    {!p.enabled
                      ? "Disabled"
                      : alert
                        ? AGENT_ALERT_LABEL[alert.category]
                        : cooling
                          ? `Cooldown ${p.cooldown_until - now}s`
                          : "Ready"}
                  </Badge>
                </div>

                {alert ? (
                  <p
                    className="line-clamp-2 text-[11px] text-muted-foreground"
                    title={alert.detail}
                  >
                    {alert.fix || alert.detail}
                  </p>
                ) : null}

                <div className="grid grid-cols-2 gap-2 rounded-lg bg-surface-raised/60 px-2.5 py-2 font-mono text-[11px]">
                  <div>
                    <div className="text-[10px] uppercase text-faint-foreground">Binary</div>
                    <div className="truncate text-foreground">{p.bin || p.kind}</div>
                  </div>
                  <div>
                    <div className="text-[10px] uppercase text-faint-foreground">Invocations</div>
                    <div className="text-foreground">
                      {calls.length > 0 ? `${passed}/${calls.length} ok` : "Idle"}
                    </div>
                  </div>
                </div>

                {memberGroups.length > 0 ? (
                  <div className="flex flex-wrap gap-1.5">
                    {memberGroups.map((gn) => (
                      <Badge key={gn} variant="accent" className="font-mono text-[10px]">
                        @{gn}
                      </Badge>
                    ))}
                  </div>
                ) : null}
              </div>
            );
          })}
        </div>
      </section>

      <section aria-label="Recent agent invocations">
        <h2 className="mb-2.5 text-sm font-semibold text-foreground">
          Recent Invocations ({recentUsage.length})
        </h2>
        <div className="overflow-hidden rounded-xl border border-surface-border bg-surface">
          <Table>
            <TableHeader>
              <TableRow>
                <TableHead>Time</TableHead>
                <TableHead>Agent</TableHead>
                <TableHead>Group</TableHead>
                <TableHead>Run ID</TableHead>
                <TableHead>Result</TableHead>
                <TableHead className="text-right">Duration</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {recentUsage.length === 0 ? (
                <TableRow>
                  <TableCell colSpan={6} className="py-8 text-center text-muted-foreground">
                    No agent invocations recorded yet.
                  </TableCell>
                </TableRow>
              ) : (
                recentUsage.map((u) => (
                  <TableRow key={`${u.timestamp}-${u.run_id}-${u.attempt}`}>
                    <TableCell className="font-mono text-muted-foreground">
                      {u.timestamp
                        ? new Date(u.timestamp * 1000).toLocaleTimeString([], { hour12: false })
                        : "—"}
                    </TableCell>
                    <TableCell>
                      <div className="flex items-center gap-2">
                        <AgentAvatar name={u.profile_id} kind={u.agent_kind} size="xs" />
                        <span className="font-mono text-xs">{u.profile_id}</span>
                      </div>
                    </TableCell>
                    <TableCell className="font-mono text-muted-foreground">{u.group}</TableCell>
                    <TableCell className="font-mono text-muted-foreground">{u.run_id}</TableCell>
                    <TableCell>
                      <Badge variant={u.passed ? "live" : u.rate_limited ? "warn" : "danger"}>
                        {u.passed
                          ? "PASS"
                          : u.rate_limited
                            ? "429 RATE LIMIT"
                            : `EXIT ${u.exit_code}`}
                      </Badge>
                    </TableCell>
                    <TableCell className="text-right font-mono tabular-nums text-muted-foreground">
                      {formatDuration(u.duration_ms)}
                    </TableCell>
                  </TableRow>
                ))
              )}
            </TableBody>
          </Table>
        </div>
      </section>
    </div>
  );
}
