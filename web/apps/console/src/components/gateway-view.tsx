import { AgentConnectPanel } from "@/components/agent-connect-panel";
import { BrandIcon } from "@/components/brand-icon";
import { Section } from "@/components/ui/section";
import { Switch } from "@/components/ui/switch";
import { cn } from "@/lib/utils";
import {
  type AgentConnectReport,
  type AgentProfile,
  type GatewaySnapshot,
  type KoboClient,
  type UsageRecord,
  agentDisplayName,
  agentRowRank,
  agentState,
  agentStatusLine,
  credentialErrorText,
  formatDuration,
  isAgentUnsupported,
  selectAgentConnection,
} from "@kobo/sdk";
import { ChevronDown, Plus } from "lucide-react";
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

/** Routing group names in plain words; unknown ones show as they are. */
const GROUP_NAME: Record<string, string> = {
  implement: "开发",
  review: "评审",
  research: "调研",
  sre: "运维",
};

/**
 * Agents as one list (magpie's Agents page: status in plain words, 接入/管理 and a toggle). Usable
 * ones lead; unsupported ones fold under 「显示其余 N 个」. Routing groups and recent calls sit
 * behind 「高级」.
 */
export function GatewayView({ gateway, connect, usage, client, onChanged }: GatewayViewProps) {
  const now = Math.floor(Date.now() / 1000);
  const profiles = gateway?.profiles ?? [];
  const groups = gateway?.groups ?? [];
  const recentUsage = usage.slice(-30).reverse();
  const [panel, setPanel] = useState<{ open: boolean; profileId?: string }>({ open: false });
  const [enabled, setEnabled] = useState<Record<string, boolean>>({});
  const [toggleError, setToggleError] = useState("");
  const [showRest, setShowRest] = useState(false);
  const [advanced, setAdvanced] = useState(false);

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

  const rows = profiles
    .map((p) => {
      const on = enabled[p.id] ?? p.enabled;
      const status = agentState({ ...p, enabled: on }, profiles, connect, now);
      // A switched-off agent keeps its connection, so that is judged as if it were on.
      const ifOn = agentState({ ...p, enabled: true }, profiles, connect, now);
      const conn = selectAgentConnection(p, ifOn, connect);
      const line = agentStatusLine(p, status, now);
      return { p, on, conn, line, rank: agentRowRank(p, line) };
    })
    .sort((a, b) => a.rank - b.rank);
  const main = rows.filter((r) => !isAgentUnsupported(r.p));
  const rest = rows.filter((r) => isAgentUnsupported(r.p));
  const shown = showRest ? rows : main;

  function row({ p, on, conn, line }: (typeof rows)[number]) {
    const passed = usage.filter((u) => u.profile_id === p.id && u.passed).length;
    const connected = conn?.label === "已接入" || conn?.label === "冷却中";
    const unsupported = isAgentUnsupported(p);
    return (
      <div key={p.id} className="flex items-center gap-3 px-4 py-3.5 sm:gap-4 sm:px-5">
        <BrandIcon brand={p.kind} />
        <div className="min-w-0 flex-1">
          <div className="flex min-w-0 items-baseline gap-2">
            <span className="truncate text-title-sm font-medium text-foreground">
              {agentDisplayName(p)}
            </span>
            <span className="hidden shrink-0 text-caption text-faint-foreground sm:inline">
              {p.id}
            </span>
          </div>
          <div
            className="flex items-start gap-1.5 text-label text-muted-foreground sm:text-body"
            title={conn ? `${conn.reason}${conn.hint ? `\n${conn.hint}` : ""}` : undefined}
          >
            <span className={cn("mt-1.5 h-1.5 w-1.5 shrink-0 rounded-full", TONE[line.tone])} />
            <span>{line.text}</span>
          </div>
        </div>
        <span className="hidden w-24 shrink-0 text-right text-label tabular-nums text-muted-foreground sm:inline">
          {passed > 0 ? `已完成 ${passed} 次任务` : ""}
        </span>
        {p.kind === "shell" || unsupported ? (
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
        {unsupported ? (
          <span className="w-10 shrink-0" />
        ) : (
          <Switch
            checked={on}
            label={`${agentDisplayName(p)} ${on ? "已启用" : "已停用"}`}
            onCheckedChange={(next) => void toggle(p.id, next)}
          />
        )}
      </div>
    );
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
          {shown.map(row)}
          {rest.length > 0 && !showRest ? (
            <button
              type="button"
              onClick={() => setShowRest(true)}
              className="flex w-full cursor-pointer items-center justify-center gap-1 py-3 text-label text-muted-foreground hover:text-foreground"
            >
              显示其余 {rest.length} 个
              <ChevronDown className="h-3.5 w-3.5" />
            </button>
          ) : null}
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

      <div className="flex flex-col gap-6">
        <button
          type="button"
          onClick={() => setAdvanced((v) => !v)}
          aria-expanded={advanced}
          className="inline-flex cursor-pointer items-center gap-1 self-start px-1 text-label text-muted-foreground hover:text-foreground"
        >
          高级
          <ChevronDown
            className={cn("h-3.5 w-3.5 transition-transform", advanced && "rotate-180")}
          />
        </button>
        {advanced ? (
          <>
            <Section
              label="分工顺序"
              count={groups.length}
              aside="每类工作按这个顺序找智能体，前一个用不了就换下一个"
            >
              {groups.length === 0 ? (
                <div className="px-4 py-6 text-center text-label text-muted-foreground">
                  还没有设置分工顺序。
                </div>
              ) : (
                groups.map((g) => (
                  <div
                    key={g.name}
                    className="flex flex-wrap items-baseline gap-x-3 gap-y-1 px-4 py-3"
                  >
                    <span className="text-body text-foreground">
                      {GROUP_NAME[g.name] ?? g.name}
                    </span>
                    <span className="text-label text-muted-foreground">
                      {g.members.map((id) => memberName(profiles, id)).join(" → ")}
                    </span>
                  </div>
                ))
              )}
            </Section>
            <RecentCalls usage={recentUsage} profiles={profiles} />
          </>
        ) : null}
      </div>
    </div>
  );
}

function memberName(profiles: AgentProfile[], id: string): string {
  const p = profiles.find((x) => x.id === id);
  return p ? agentDisplayName(p) : id;
}

function RecentCalls({ usage, profiles }: { usage: UsageRecord[]; profiles: AgentProfile[] }) {
  return (
    <Section label="最近调用" count={usage.length}>
      {usage.length === 0 ? (
        <div className="px-4 py-6 text-center text-label text-muted-foreground">
          还没有智能体调用记录。
        </div>
      ) : (
        usage.map((u) => (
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
            <span className="w-36 shrink-0 truncate text-foreground">
              {memberName(profiles, u.profile_id)}
            </span>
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
  );
}
