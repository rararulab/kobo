import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import {
  type AgentLoginStatus,
  type KoboClient,
  credentialErrorText,
  credentialValueError,
} from "@kobo/sdk";
import { ExternalLink } from "lucide-react";
import { useEffect, useRef, useState } from "react";

const POLL_MS = 2000;

interface LoginPanelProps {
  client: KoboClient;
  profileId: string;
  /** "ChatGPT" */
  account: string;
  /** Signed in: drop saved keys, which would win over the login. */
  onDone: () => Promise<void>;
}

/** Signs in with a subscription: open the vendor's page, then enter or paste back a code. */
export function LoginPanel({ client, profileId, account, onDone }: LoginPanelProps) {
  const [status, setStatus] = useState<AgentLoginStatus>();
  const [code, setCode] = useState("");
  const [sent, setSent] = useState(false);
  const [error, setError] = useState("");
  const active = status?.state === "starting" || status?.state === "waiting";
  const activeRef = useRef(false);
  activeRef.current = active;

  async function step(action: "start" | "status" | "submit", value?: string) {
    try {
      const next = await client.agentLogin({ profile_id: profileId, action, code: value });
      if (next.state === "failed") {
        setError(next.error ? `登录没有完成：${next.error}` : "登录没有完成，请重新登录。");
      }
      if (next.state === "done") await onDone();
      setStatus(next);
    } catch (err) {
      setStatus(undefined);
      setError(credentialErrorText(err));
    }
  }

  // biome-ignore lint/correctness/useExhaustiveDependencies: each answer schedules the next poll
  useEffect(() => {
    if (!active) return;
    const timer = setTimeout(() => void step("status"), POLL_MS);
    return () => clearTimeout(timer);
  }, [status]);

  // Closing the dialog ends a sign-in under way.
  useEffect(
    () => () => {
      if (!activeRef.current) return;
      client.agentLogin({ profile_id: profileId, action: "cancel" }).catch(() => undefined);
    },
    [client, profileId],
  );

  function start() {
    setError("");
    setCode("");
    setSent(false);
    setStatus({ state: "starting", url: "", code: "", paste_back: false, error: "" });
    void step("start");
  }

  function submit() {
    const value = code.trim();
    const bad = credentialValueError(value);
    setError(bad ?? "");
    if (bad) return;
    setSent(true);
    void step("submit", value);
  }

  return (
    <div className="flex flex-col gap-3 text-body text-muted-foreground">
      {status?.state === "waiting" ? (
        <>
          {status.code ? (
            <div className="flex flex-col gap-1">
              打开登录页，输入这个代码：
              <span className="select-all font-mono text-title text-foreground">{status.code}</span>
            </div>
          ) : null}
          <Button asChild>
            <a href={status.url} target="_blank" rel="noreferrer">
              打开 {account} 登录页
              <ExternalLink className="h-4 w-4" />
            </a>
          </Button>
          {status.paste_back ? (
            <form
              className="flex items-center gap-2"
              onSubmit={(e) => {
                e.preventDefault();
                submit();
              }}
            >
              <Input
                autoComplete="off"
                spellCheck={false}
                value={code}
                onChange={(e) => setCode(e.target.value)}
                placeholder="登录后，粘贴页面给出的代码"
                aria-label="登录页给出的代码"
                className="font-mono"
              />
              <Button type="submit" disabled={sent || code.trim() === ""}>
                {sent ? "确认中…" : "完成"}
              </Button>
            </form>
          ) : null}
        </>
      ) : (
        <Button onClick={start} disabled={active}>
          {active ? "正在准备…" : `用 ${account} 账号登录`}
        </Button>
      )}
      <div aria-live="polite" className="text-caption">
        {error ? (
          <span className="text-[var(--state-danger)]">{error}</span>
        ) : status?.state === "done" ? (
          <span className="text-[var(--state-live)]">已登录，下一次运行就会用它。</span>
        ) : status?.state === "waiting" && !status.paste_back ? (
          "登录后这里会自动更新。"
        ) : null}
      </div>
    </div>
  );
}
