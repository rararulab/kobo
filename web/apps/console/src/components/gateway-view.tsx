import { AgentAvatar } from "@/components/status-glyphs";
import { Section } from "@/components/ui/section";
import { cn } from "@/lib/utils";
import {
  AGENT_ALERT_LABEL,
  type AgentConnectReport,
  type GatewaySnapshot,
  type UsageRecord,
  formatDuration,
  isProfileCoolingDown,
  selectAgentAlerts,
  selectAgentConnection,
} from "@kobo/sdk";

interface GatewayViewProps {
  gateway?: GatewaySnapshot;
  /** k8s connection per profile; absent before the coordinator first saves one. */
  connect?: AgentConnectReport | null;
  usage: UsageRecord[];
}

const TONE = {
  live: "bg-[var(--state-live)]",
  warn: "bg-[var(--state-warn)]",
  danger: "bg-[var(--state-danger)]",
  off: "bg-faint-foreground",
} as const;

/** Agents as one list (status in plain words, the fix inline), then routing groups, then recent calls. */
export function GatewayView({ gateway, connect, usage }: GatewayViewProps) {
  const now = Math.floor(Date.now() / 1000);
  const profiles = gateway?.profiles ?? [];
  const groups = gateway?.groups ?? [];
  const recentUsage = usage.slice(-30).reverse();
  const alertById = new Map(
    (gateway ? selectAgentAlerts(gateway, now) : []).map((a) => [a.profile_id, a]),
  );

  return (
    <div className="flex flex-col gap-8">
      <Section label="智能体" count={profiles.length}>
        {profiles.map((p) => {
          const alert = p.enabled ? alertById.get(p.id) : undefined;
          const cooling = isProfileCoolingDown(p, now);
          const conn = p.enabled ? selectAgentConnection(p, connect, now) : null;
          const calls = usage.filter((u) => u.profile_id === p.id);
          const passed = calls.filter((u) => u.passed).length;
          const memberOf = groups.filter((g) => g.members.includes(p.id)).map((g) => g.name);
          const [tone, status] = !p.enabled
            ? (["off", "已停用"] as const)
            : conn
              ? ([conn.tone, conn.label] as const)
              : alert
                ? ([
                    alert.category === "quota" ? "warn" : "danger",
                    AGENT_ALERT_LABEL[alert.category],
                  ] as const)
                : cooling
                  ? (["warn", `冷却中 ${p.cooldown_until - now}s`] as const)
                  : (["live", "就绪"] as const);
          return (
            <div key={p.id} className="flex items-center gap-3.5 px-4 py-3">
              <AgentAvatar name={p.id} kind={p.kind} size="md" />
              <div className="min-w-0 flex-1">
                <div className="truncate text-body text-foreground">{p.id}</div>
                <div className="flex items-center gap-1.5 text-caption text-muted-foreground">
                  <span className={cn("h-1.5 w-1.5 shrink-0 rounded-full", TONE[tone])} />
                  <span className="shrink-0">{status}</span>
                  <span className="truncate" title={conn?.reason ?? alert?.detail}>
                    ·{" "}
                    {conn
                      ? conn.hint || conn.reason
                      : alert?.fix || `${p.kind} · ${p.model || "默认模型"}`}
                  </span>
                </div>
              </div>
              {memberOf.length > 0 ? (
                <span className="hidden text-label text-muted-foreground md:inline">
                  {memberOf.join(" · ")}
                </span>
              ) : null}
              <span className="w-20 shrink-0 text-right text-label tabular-nums text-muted-foreground">
                {calls.length > 0 ? `${passed}/${calls.length} 成功` : "空闲"}
              </span>
            </div>
          );
        })}
      </Section>

      <Section label="路由组" count={groups.length} aside="按顺序尝试，直到有一个响应">
        {groups.length === 0 ? (
          <div className="px-4 py-6 text-center text-label text-muted-foreground">
            未配置路由组。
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

      <Section label="最近调用" count={recentUsage.length}>
        {recentUsage.length === 0 ? (
          <div className="px-4 py-6 text-center text-label text-muted-foreground">
            还没有智能体调用记录。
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
                {u.passed ? "通过" : u.rate_limited ? "被限流" : `退出码 ${u.exit_code}`}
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
