import { BrandIcon } from "@/components/brand-icon";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogDescription, DialogTitle } from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { LoginPanel } from "@/pages/agents/login-panel";
import {
  type AgentProvider,
  type KoboClient,
  PROVIDER_SETUP,
  credentialErrorText,
  credentialValueError,
} from "@kobo/sdk";
import { Check, Copy, ExternalLink } from "lucide-react";
import { useState } from "react";

interface ConnectDialogProps {
  /** Closed without one. */
  provider?: AgentProvider;
  client: KoboClient;
  onClose: () => void;
  onChanged: () => void;
}

/** 接入: sign in with a subscription, or paste one key, saved for every profile of the provider. */
export function ConnectDialog({ provider, client, onClose, onChanged }: ConnectDialogProps) {
  const [value, setValue] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [done, setDone] = useState("");
  const setup = provider ? PROVIDER_SETUP[provider.kind] : undefined;
  if (!provider || !setup) return null;
  const { profiles, savedKeys } = provider;
  // ponytail: a login signs in one profile; claude and codex have one each. Loop when they have more.
  const first = profiles[0];

  async function run(work: () => Promise<void>, message: string) {
    setBusy(true);
    setError("");
    setDone("");
    try {
      await work();
      setValue("");
      setDone(message);
    } catch (err) {
      setError(credentialErrorText(err));
    } finally {
      setBusy(false);
      onChanged();
    }
  }

  async function clear(keys: string[]) {
    for (const key of keys) {
      for (const p of profiles) await client.clearAgentCredential({ profile_id: p.id, key });
    }
  }

  function save() {
    const v = value.trim();
    const bad = credentialValueError(v);
    if (bad || !setup) return setError(bad ?? "");
    const key = setup.keyFor(v);
    void run(async () => {
      for (const p of profiles) {
        await client.setAgentCredential({ profile_id: p.id, key, value: v });
      }
      // An older key of the other sort would win over the new one.
      await clear(savedKeys.filter((k) => k !== key));
    }, "已保存，下一次运行就会用它。");
  }

  const keyForm = (
    <>
      {setup.tokenCommand ? (
        <div className="flex flex-col gap-2 text-body text-muted-foreground">
          在你的电脑上运行这条命令，登录后复制它给出的令牌：
          <Command text={setup.tokenCommand} />
        </div>
      ) : null}

      <form
        className="flex flex-col gap-2"
        onSubmit={(e) => {
          e.preventDefault();
          save();
        }}
      >
        <div className="flex items-center gap-2">
          <Input
            type="password"
            autoComplete="off"
            spellCheck={false}
            value={value}
            onChange={(e) => setValue(e.target.value)}
            placeholder={`粘贴 ${setup.accepts}`}
            aria-label={`${provider.name} ${setup.accepts}`}
            className="font-mono"
          />
          <Button type="submit" disabled={busy || value.trim() === ""}>
            {busy ? "保存中…" : "保存"}
          </Button>
        </div>
        <div aria-live="polite" className="text-caption text-muted-foreground">
          {error ? (
            <span className="text-[var(--state-danger)]">{error}</span>
          ) : done ? (
            <span className="text-[var(--state-live)]">{done}</span>
          ) : (
            "保存后不会再显示。"
          )}
        </div>
        <a
          href={setup.keyUrl}
          target="_blank"
          rel="noreferrer"
          className="inline-flex items-center gap-1 self-start text-caption text-foreground underline underline-offset-2"
        >
          {setup.tokenCommand ? "或者创建 API Key" : "创建 API Key"}
          <ExternalLink className="h-3 w-3" />
        </a>
      </form>
    </>
  );

  return (
    <Dialog open onOpenChange={(open) => (open ? undefined : onClose())}>
      <DialogContent className="flex max-h-[84vh] w-[min(480px,94vw)] flex-col gap-5 overflow-y-auto bg-surface p-6">
        <div className="flex items-center gap-3">
          <BrandIcon brand={provider.kind} />
          <DialogTitle className="min-w-0 flex-1 text-title-sm font-medium text-foreground">
            {provider.connected ? "管理" : "接入"} {provider.name}
          </DialogTitle>
          <Button variant="ghost" size="sm" onClick={onClose}>
            关闭
          </Button>
        </div>

        {setup.login && first ? (
          <>
            <LoginPanel
              client={client}
              profileId={first.id}
              account={setup.login}
              onDone={async () => {
                await clear(savedKeys);
                onChanged();
              }}
            />
            <details className="border-t border-border pt-4 text-body text-muted-foreground">
              <summary className="cursor-pointer text-caption">改用密钥</summary>
              <div className="mt-3 flex flex-col gap-4">{keyForm}</div>
            </details>
          </>
        ) : (
          keyForm
        )}

        {savedKeys.length > 0 ? (
          <div className="flex items-center justify-between gap-2 border-t border-border pt-4 text-caption text-muted-foreground">
            已保存密钥，粘贴新的会替换它。
            <Button
              variant="ghost"
              size="sm"
              disabled={busy}
              onClick={() => void run(() => clear(savedKeys), "已移除。")}
            >
              移除
            </Button>
          </div>
        ) : null}
        <DialogDescription className="sr-only">
          {setup.login
            ? `用 ${setup.login} 账号登录，或者粘贴密钥。`
            : `粘贴 ${setup.accepts} 并保存。`}
        </DialogDescription>
      </DialogContent>
    </Dialog>
  );
}

function Command({ text }: { text: string }) {
  const [copied, setCopied] = useState(false);
  return (
    <div className="flex items-center gap-2 rounded-lg bg-code-bg py-1 pl-3 pr-1">
      <code className="min-w-0 flex-1 break-all font-mono text-caption text-foreground">
        {text}
      </code>
      <Button
        variant="ghost"
        size="icon"
        aria-label="复制命令"
        onClick={() => {
          void navigator.clipboard?.writeText(text);
          setCopied(true);
        }}
      >
        {copied ? <Check className="h-4 w-4" /> : <Copy className="h-4 w-4" />}
      </Button>
    </div>
  );
}
