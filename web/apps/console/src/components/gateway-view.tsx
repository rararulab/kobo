import { AgentConnectPanel } from "@/components/agent-connect-panel";
import { BrandIcon } from "@/components/brand-icon";
import { Section } from "@/components/ui/section";
import { Switch } from "@/components/ui/switch";
import { cn } from "@/lib/utils";
import {
  type AgentConnectReport,
  type GatewaySnapshot,
  type KoboClient,
  type UsageRecord,
  agentStatusLine,
  credentialErrorText,
  formatDuration,
  selectAgentConnection,
} from "@kobo/sdk";
import { Plus } from "lucide-react";
import { useState } from "react";

interface GatewayViewProps {
  gateway?: GatewaySnapshot;
  /** k8s connection per profile; absent before the coordinator first saves one. */
  connect?: AgentConnectReport | null;
  usage: UsageRecord[];
  client: KoboClient;
  /** Refetch telemetry after a change. */
  onChanged: () => void;
}

const TONE = {
  live: "bg-[var(--state-live)]",
  warn: "bg-[var(--state-warn)]",
  danger: "bg-[var(--state-danger)]",
  off: "bg-faint-foreground",
} as const;

/** Agents as one list (magpie's Agents page: status in plain words, 接入/管理 and a toggle), then routing groups, then recent calls. */
export function GatewayView({ gateway, connect, usage, client, onChanged }: GatewayViewProps) {
  const now = Math.floor(Date.now() / 1000);
  const profiles = gateway?.profiles ?? [];
  const groups = gateway?.groups ?? [];
  const recentUsage = usage.slice(-30).reverse();
  const [panel, setPanel] = useState<{ open: boolean; profileId?: string }>({ open: false });
  const [enabled, setEnabled] = useState<Record<string, boolean>>({});
  const [toggleError, setToggleError] = useState("");

  async function toggle(id: string, next: boolean) {
    setEnabled((m) => ({ ...m, [id]: next }));
    setToggleError("");
    try {
      await client.setAgentEnabled({ profile_id: id, enabled: next });
      onChanged();
    } catch (err) {
      setEnabled((m) => ({ ...m, [id]: !next }));
      setToggleError(credentialErrorText(err));
    }
  }

  return (
    <div className="flex flex-col gap-8">
      <div className="flex flex-col gap-2">
        <div className="divide-y divide-border overflow-hidden rounded-2xl border border-surface-border bg-surface">
          {profiles.length === 0 ? (
            <div className="px-4 py-6 text-center text-label text-muted-foreground">
              还没有智能体。
            </div>
          ) : null}
          {profiles.map((p) => {
            const on = enabled[p.id] ?? p.enabled;
            const conn = selectAgentConnection(p, connect, now);
            const line = agentStatusLine({ ...p, enabled: on }, conn, now);
            const calls = usage.filter((u) => u.profile_id === p.id);
            const passed = calls.filter((u) => u.passed).length;
            const connected = conn?.label === "已接入" || conn?.label === "冷却中";
            return (
              <div key={p.id} className="flex items-center gap-4 px-5 py-3.5">
                <BrandIcon brand={p.kind} />
                <div className="min-w-0 flex-1">
                  <div className="truncate text-title-sm font-medium text-foreground">{p.id}</div>
                  <div
                    className="flex items-center gap-1.5 text-body text-muted-foreground"
                    title={conn ? `${conn.reason}${conn.hint ? `\n${conn.hint}` : ""}` : undefined}
                  >
                    <span className={cn("h-1.5 w-1.5 shrink-0 rounded-full", TONE[line.tone])} />
                    <span className="truncate">{line.text}</span>
                  </div>
                </div>
                <span className="hidden w-20 shrink-0 text-right text-label tabular-nums text-muted-foreground sm:inline">
                  {calls.length > 0 ? `${passed}/${calls.length} 成功` : "空闲"}
                </span>
                {p.kind === "shell" || p.kind === "agy" ? (
                  <span className="w-16 shrink-0" />
                ) : (
                  <button
                    type="button"
                    onClick={() => setPanel({ open: true, profileId: p.id })}
                    className="h-8 w-16 shrink-0 rounded-lg bg-muted text-label text-foreground transition-colors hover:bg-surface-hover"
                  >
                    {connected ? "管理" : "接入"}
                  </button>
                )}
                <Switch
                  checked={on}
                  label={`${p.id} ${on ? "已启用" : "已停用"}`}
                  onCheckedChange={(next) => void toggle(p.id, next)}
                />
              </div>
            );
          })}
        </div>
        <div className="flex items-center px-1">
          {toggleError ? (
            <span className="text-caption text-[var(--state-danger)]">{toggleError}</span>
          ) : null}
          <button
            type="button"
            onClick={() => setPanel({ open: true })}
            className="ml-auto inline-flex items-center gap-1 text-label text-muted-foreground hover:text-foreground"
          >
            <Plus className="h-3.5 w-3.5" />
            接入智能体
          </button>
        </div>
      </div>
      <AgentConnectPanel
        open={panel.open}
        onOpenChange={(open) => setPanel((s) => ({ ...s, open }))}
        client={client}
        profiles={profiles}
        connect={connect}
        profileId={panel.profileId}
        onChanged={onChanged}
      />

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
