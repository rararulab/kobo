import { BrandIcon } from "@/components/brand-icon";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogDescription, DialogTitle } from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { cn } from "@/lib/utils";
import {
  AGENT_TILES,
  AGENT_TILE_SECTIONS,
  type AgentConnectReport,
  type AgentProfile,
  type AgentTile,
  type KoboClient,
  agentDisplayName,
  agentLoginCommand,
  credentialErrorText,
  credentialValueError,
  filterAgentTiles,
  isTileConfigured,
} from "@kobo/sdk";
import { Check, ChevronLeft, Copy, ExternalLink } from "lucide-react";
import { useEffect, useState } from "react";

const LOGIN_STEP: Record<string, string> = {
  claude: "在打开的终端里运行 claude，输入 /login 按提示登录",
  codex: "在打开的终端里运行 codex login --device-auth，按提示登录",
  gemini: "在打开的终端里运行 gemini，选择 Login with Google",
};

interface AgentConnectPanelProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  client: KoboClient;
  profiles: AgentProfile[];
  connect?: AgentConnectReport | null;
  /** 管理: one profile's saved keys and only its kind's tiles. */
  profileId?: string;
  onChanged: () => void;
}

/** 接入智能体: a searchable tile grid (订阅登录 / API Key), then a one-step form. */
export function AgentConnectPanel(props: AgentConnectPanelProps) {
  const { open, onOpenChange, profiles, connect, profileId } = props;
  const [query, setQuery] = useState("");
  const [tile, setTile] = useState<AgentTile | null>(null);
  useEffect(() => {
    if (!open) {
      setTile(null);
      setQuery("");
    }
  }, [open]);

  const managed = profileId ? profiles.find((p) => p.id === profileId) : undefined;
  const tiles = filterAgentTiles(AGENT_TILES, query).filter(
    (t) => !managed || t.kind === managed.kind,
  );
  const title = managed ? `管理 ${agentDisplayName(managed)}` : "接入智能体";

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="top-[8%] flex max-h-[84vh] w-[min(880px,94vw)] flex-col gap-5 overflow-y-auto bg-page-canvas p-6">
        <div className="flex items-center gap-3">
          {tile ? (
            <Button variant="ghost" size="sm" onClick={() => setTile(null)}>
              <ChevronLeft className="h-4 w-4" />
              返回
            </Button>
          ) : null}
          <DialogTitle className="text-body font-medium text-muted-foreground">
            {tile ? tile.name : title}
          </DialogTitle>
          {tile ? null : (
            <Input
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              placeholder="查找智能体…"
              className="ml-auto w-56 bg-surface"
            />
          )}
          <Button
            variant="ghost"
            size="sm"
            className={tile ? "ml-auto" : ""}
            onClick={() => onOpenChange(false)}
          >
            关闭
          </Button>
        </div>
        <DialogDescription className="sr-only">
          选择一种方式接入编码智能体；保存的密钥只写入集群 secret，不会再显示。
        </DialogDescription>

        {tile ? (
          <TileForm
            {...props}
            tile={tile}
            onSaved={() => {
              props.onChanged();
              setTile(null);
            }}
          />
        ) : (
          <>
            {managed ? <SavedKeys {...props} profile={managed} /> : null}
            {AGENT_TILE_SECTIONS.map((s) => {
              const list = tiles.filter((t) => t.section === s.id);
              if (list.length === 0) return null;
              return (
                <section key={s.id} className="flex flex-col gap-2">
                  <div className="text-label text-muted-foreground">{s.label}</div>
                  <div className="grid grid-cols-1 gap-2.5 sm:grid-cols-2 md:grid-cols-3">
                    {list.map((t) => (
                      <TileButton
                        key={t.id}
                        tile={t}
                        done={isTileConfigured(t, connect)}
                        onPick={() => setTile(t)}
                      />
                    ))}
                  </div>
                </section>
              );
            })}
            {tiles.length === 0 ? (
              <div className="py-8 text-center text-label text-muted-foreground">
                没有匹配的智能体
              </div>
            ) : null}
          </>
        )}
      </DialogContent>
    </Dialog>
  );
}

function TileButton({
  tile,
  done,
  onPick,
}: { tile: AgentTile; done: boolean; onPick: () => void }) {
  return (
    <button
      type="button"
      onClick={onPick}
      className={cn(
        "flex items-center gap-3 rounded-xl border border-surface-border bg-surface px-3.5 py-3 text-left transition-colors hover:bg-surface-hover",
        done && "opacity-55",
      )}
    >
      <BrandIcon brand={tile.id} className="h-7 w-7" />
      <span className="min-w-0 flex-1">
        <span className="block truncate text-body text-foreground">{tile.name}</span>
        <span className="block truncate text-label text-muted-foreground">{tile.sub}</span>
      </span>
      {done ? (
        <Check className="h-4 w-4 shrink-0 text-[var(--state-live)]" aria-label="已配置" />
      ) : null}
    </button>
  );
}

/** Saved key names only ("● KEY · 已保存"), each with 清除. Values are never shown. */
function SavedKeys({
  client,
  connect,
  profile,
  onChanged,
}: AgentConnectPanelProps & { profile: AgentProfile }) {
  const keys = connect?.profiles.find((c) => c.id === profile.id)?.set_keys ?? [];
  const [busy, setBusy] = useState("");
  const [msg, setMsg] = useState("");
  async function clear(key: string) {
    setBusy(key);
    setMsg("");
    try {
      await client.clearAgentCredential({ profile_id: profile.id, key });
      setMsg(`已清除 ${key}`);
      onChanged();
    } catch (err) {
      setMsg(credentialErrorText(err));
    } finally {
      setBusy("");
    }
  }
  return (
    <section className="flex flex-col gap-2">
      <div className="text-label text-muted-foreground">已保存的密钥</div>
      <div className="divide-y divide-border rounded-xl border border-surface-border bg-surface">
        {keys.length === 0 ? (
          <div className="px-4 py-3 text-label text-muted-foreground">还没有从控制台保存密钥。</div>
        ) : (
          keys.map((k) => (
            <div key={k} className="flex items-center gap-2 px-4 py-2.5 text-label">
              <span className="h-1.5 w-1.5 rounded-full bg-[var(--state-live)]" />
              <span className="font-mono text-foreground">{k}</span>
              <span className="text-muted-foreground">· 已保存</span>
              <Button
                variant="ghost"
                size="sm"
                className="ml-auto"
                disabled={busy !== ""}
                onClick={() => void clear(k)}
              >
                {busy === k ? "清除中…" : "清除"}
              </Button>
            </div>
          ))
        )}
      </div>
      {msg ? <div className="text-caption text-muted-foreground">{msg}</div> : null}
    </section>
  );
}

function TileForm({
  client,
  profiles,
  profileId,
  tile,
  onSaved,
}: AgentConnectPanelProps & { tile: AgentTile; onSaved: () => void }) {
  const candidates = profiles.filter((p) => p.kind === tile.kind);
  const [target, setTarget] = useState(profileId ?? candidates[0]?.id ?? "");
  const [value, setValue] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [saved, setSaved] = useState(false);

  if (candidates.length === 0) {
    return (
      <div className="rounded-xl border border-surface-border bg-surface px-4 py-6 text-label text-muted-foreground">
        还没有 {tile.kind} 智能体：先在网关配置里加一个 {tile.kind} 账号。
      </div>
    );
  }

  async function save() {
    const v = value.trim();
    const bad = credentialValueError(v);
    if (bad || !tile.key) return setError(bad ?? "");
    setBusy(true);
    setError("");
    try {
      await client.setAgentCredential({ profile_id: target, key: tile.key, value: v });
      setValue("");
      setSaved(true);
      window.setTimeout(onSaved, 900);
    } catch (err) {
      setError(credentialErrorText(err));
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="flex flex-col gap-4 rounded-2xl border border-surface-border bg-surface p-5">
      <div className="flex items-center gap-3">
        <BrandIcon brand={tile.id} />
        <div className="min-w-0 flex-1">
          <div className="text-body text-foreground">{tile.name}</div>
          <div className="text-label text-muted-foreground">{tile.sub}</div>
        </div>
        <select
          value={target}
          disabled={Boolean(profileId)}
          onChange={(e) => setTarget(e.target.value)}
          aria-label="接入到哪个智能体"
          className="h-8 rounded-lg border-[0.5px] border-surface-border bg-muted px-2.5 text-label text-foreground"
        >
          {candidates.map((p) => (
            <option key={p.id} value={p.id}>
              {agentDisplayName(p)}（{p.id}）
            </option>
          ))}
        </select>
      </div>

      {tile.key ? (
        <div className="flex flex-col gap-2">
          <div className="text-label text-muted-foreground">
            {tile.steps ?? "创建一个 API Key，粘贴到这里。"}
            {tile.link ? (
              <a
                href={tile.link.href}
                target="_blank"
                rel="noreferrer"
                className="ml-1.5 inline-flex items-center gap-1 text-foreground underline-offset-2 hover:underline"
              >
                {tile.link.label}
                <ExternalLink className="h-3 w-3" />
              </a>
            ) : null}
          </div>
          <div className="flex items-center gap-2">
            <Input
              type="password"
              autoComplete="off"
              spellCheck={false}
              value={value}
              onChange={(e) => {
                setValue(e.target.value);
                setSaved(false);
              }}
              placeholder={tile.key}
              aria-label={tile.key}
              className="font-mono"
            />
            <Button onClick={() => void save()} disabled={busy || value.trim() === ""}>
              {busy ? "保存中…" : "保存"}
            </Button>
          </div>
          <div className="text-caption text-muted-foreground">
            {saved ? (
              <span className="text-[var(--state-live)]">● {tile.key} · 已保存</span>
            ) : error ? (
              <span className="text-[var(--state-danger)]">{error}</span>
            ) : (
              "只写入集群里该智能体的 secret，保存后不会再显示；下一次运行生效。"
            )}
          </div>
        </div>
      ) : null}

      {tile.section === "subscription" ? <LoginSteps kind={tile.kind} profileId={target} /> : null}
    </div>
  );
}

/** Subscription logins (not a token) still run `kobo agent login` in a pod: show the command. */
function LoginSteps({ kind, profileId }: { kind: string; profileId: string }) {
  const cmd = agentLoginCommand(profileId);
  const [copied, setCopied] = useState(false);
  return (
    <div className="flex flex-col gap-2 border-t border-border pt-4">
      <div className="text-label text-muted-foreground">
        {kind === "claude" ? "或者用订阅账号登录（不用令牌）：" : "用订阅账号登录："}
        在装有 kubectl 的电脑上运行
      </div>
      <div className="flex items-center gap-2 rounded-lg bg-code-bg px-3 py-2">
        <code className="min-w-0 flex-1 overflow-x-auto whitespace-nowrap font-mono text-caption text-foreground">
          {cmd}
        </code>
        <Button
          variant="ghost"
          size="icon"
          aria-label="复制命令"
          onClick={() => {
            void navigator.clipboard?.writeText(cmd);
            setCopied(true);
          }}
        >
          {copied ? <Check className="h-4 w-4" /> : <Copy className="h-4 w-4" />}
        </Button>
      </div>
      <div className="text-caption text-muted-foreground">
        {LOGIN_STEP[kind] ?? "在打开的终端里完成登录"}，然后输入
        exit。登录保存在该智能体自己的目录里。
      </div>
    </div>
  );
}
