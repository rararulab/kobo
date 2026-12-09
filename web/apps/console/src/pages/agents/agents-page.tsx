import { BrandIcon } from "@/components/brand-icon";
import { Section } from "@/components/ui/section";
import { Switch } from "@/components/ui/switch";
import { cn } from "@/lib/utils";
import { ConnectDialog } from "@/pages/agents/connect-dialog";
import {
  type AgentConnectReport,
  type AgentProfile,
  type AgentProvider,
  type GatewaySnapshot,
  type KoboClient,
  PROVIDER_SETUP,
  type UsageRecord,
  credentialErrorText,
  formatDuration,
  providerName,
  selectAgentProviders,
} from "@kobo/sdk";
import { ChevronDown } from "lucide-react";
import { useState } from "react";

interface AgentsPageProps {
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
 * One row per provider: status in plain words, 接入/管理 and a toggle. Kobo's profiles per role stay
 * out of sight. Routing order and recent calls sit behind 「高级」.
 */
export function AgentsPage({ gateway, connect, usage, client, onChanged }: AgentsPageProps) {
  const now = Math.floor(Date.now() / 1000);
  const profiles = gateway?.profiles ?? [];
  const groups = gateway?.groups ?? [];
  const recentUsage = usage.slice(-30).reverse();
  const [selected, setSelected] = useState("");
  const [enabled, setEnabled] = useState<Record<string, boolean>>({});
  const [toggleError, setToggleError] = useState("");
  const [advanced, setAdvanced] = useState(false);

  const providers = selectAgentProviders(
    { profiles: profiles.map((p) => ({ ...p, enabled: enabled[p.id] ?? p.enabled })) },
    connect,
    now,
  );

  async function toggle(provider: AgentProvider, next: boolean) {
    setToggleError("");
    for (const { id } of provider.profiles) {
      setEnabled((m) => ({ ...m, [id]: next }));
      try {
        await client.setAgentEnabled({ profile_id: id, enabled: next });
      } catch (err) {
        setEnabled((m) => ({ ...m, [id]: !next }));
        setToggleError(credentialErrorText(err));
      }
    }
    onChanged();
  }

  function row(provider: AgentProvider) {
    const ids = new Set(provider.profiles.map((p) => p.id));
    const passed = usage.filter((u) => ids.has(u.profile_id) && u.passed).length;
    return (
      <div key={provider.key} className="flex items-center gap-4 px-5 py-3.5">
        <BrandIcon brand={provider.kind} />
        <div className="min-w-0 flex-1">
          <div className="truncate text-title-sm font-medium text-foreground">{provider.name}</div>
          <div className="flex items-center gap-1.5 text-body text-muted-foreground">
            <span className={cn("h-1.5 w-1.5 shrink-0 rounded-full", TONE[provider.line.tone])} />
            <span className="truncate">{provider.line.text}</span>
          </div>
        </div>
        <span className="hidden shrink-0 text-right text-label tabular-nums text-muted-foreground sm:inline">
          {passed > 0 ? `已完成 ${passed} 次任务` : ""}
        </span>
        {PROVIDER_SETUP[provider.kind] ? (
          <button
            type="button"
            aria-label={`${provider.connected ? "管理" : "接入"} ${provider.name}`}
            onClick={() => setSelected(provider.key)}
            className="h-8 w-16 shrink-0 rounded-lg bg-muted text-label text-foreground transition-colors hover:bg-surface-hover pointer-coarse:h-11"
          >
            {provider.connected ? "管理" : "接入"}
          </button>
        ) : null}
        <Switch
          checked={provider.enabled}
          label={`${provider.name} ${provider.enabled ? "已启用" : "已停用"}`}
          onCheckedChange={(next) => void toggle(provider, next)}
        />
      </div>
    );
  }

  return (
    <div className="flex flex-col gap-8">
      <div className="flex flex-col gap-2">
        <div className="divide-y divide-border overflow-hidden rounded-2xl border border-surface-border bg-surface">
          {providers.length === 0 ? (
            <div className="px-4 py-6 text-center text-label text-muted-foreground">
              还没有智能体。
            </div>
          ) : null}
          {providers.map(row)}
        </div>
        {toggleError ? (
          <span className="px-1 text-caption text-[var(--state-danger)]">{toggleError}</span>
        ) : null}
      </div>
      <ConnectDialog
        key={selected}
        provider={providers.find((p) => p.key === selected)}
        client={client}
        onClose={() => setSelected("")}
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
                      {[...new Set(g.members.map((id) => memberName(profiles, id)))].join(
                        "，然后 ",
                      )}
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
  return p ? providerName(p.kind) : id;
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
