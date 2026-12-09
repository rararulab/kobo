import { Button } from "@/components/ui/button";
import { Lock, ShieldCheck } from "lucide-react";

interface LoginGateProps {
  oauthConfigured: boolean;
}

export function LoginGate({ oauthConfigured }: LoginGateProps) {
  return (
    <div className="grid min-h-dvh place-items-center bg-app-shell px-4 text-foreground">
      <div className="w-full max-w-sm rounded-2xl border border-surface-border bg-surface p-6 shadow-[var(--floating-shadow)]">
        <div className="mb-4 flex items-center gap-3">
          <span className="grid h-8 w-8 place-items-center rounded-lg bg-primary text-label font-semibold text-primary-foreground shadow-[var(--surface-shadow)]">
            工
          </span>
          <div>
            <h1 className="text-body font-semibold leading-tight">Kobo 控制台</h1>
            <p className="text-caption text-muted-foreground">登录后继续</p>
          </div>
        </div>

        {oauthConfigured ? (
          <div className="flex flex-col gap-3">
            <p className="text-label text-muted-foreground">
              请使用已授权的 GitHub 账号登录，查看实时的工厂流水线、智能体和运行记录。
            </p>
            <Button asChild className="w-full">
              <a href="/auth/login">
                <ShieldCheck className="h-3.5 w-3.5" />
                使用 GitHub 登录
              </a>
            </Button>
          </div>
        ) : (
          <div className="flex flex-col gap-2.5">
            <div className="flex items-center gap-2 text-caption font-medium text-[var(--state-warn)]">
              <Lock className="h-3.5 w-3.5" />
              已锁定（默认拒绝访问）
            </div>
            <p className="text-label text-muted-foreground">
              在这个 Cloudflare Worker 上配置好 GitHub OAuth 凭据之前，所有 API 端点都处于锁定状态：
            </p>
            <pre className="m-0 overflow-x-auto rounded border border-border bg-[var(--code-bg)] p-2.5 font-mono text-micro text-muted-foreground">
              {"wrangler secret put GITHUB_CLIENT_ID\nwrangler secret put GITHUB_CLIENT_SECRET"}
            </pre>
            <p className="text-micro text-muted-foreground">
              回调地址：{" "}
              <code className="font-mono text-foreground">
                {`${window.location.origin}/auth/callback`}
              </code>
            </p>
          </div>
        )}
      </div>
    </div>
  );
}
