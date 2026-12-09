import { Button } from "@/components/ui/button";
import { Lock, ShieldCheck } from "lucide-react";

interface LoginGateProps {
  oauthConfigured: boolean;
}

export function LoginGate({ oauthConfigured }: LoginGateProps) {
  return (
    <div className="flex min-h-dvh flex-col bg-app-shell px-4 text-foreground">
      <main className="mx-auto flex w-full max-w-[560px] flex-1 flex-col justify-center gap-6 py-12">
        <p className="flex items-center gap-2.5 text-title-sm font-semibold">
          <span
            aria-hidden="true"
            className="grid h-8 w-8 place-items-center rounded-lg bg-primary text-label text-primary-foreground"
          >
            工
          </span>
          Kobo 工房
        </p>
        <h1 className="text-figure font-semibold">
          <span className="inline-block">说出需求，</span>
          <span className="inline-block">工厂把它做完。</span>
        </h1>
        <p className="text-title-sm text-muted-foreground">
          Kobo
          是一座自动运转的软件工厂：智能体负责规划、开发、验证和发布，人只做关键决定。它也用同一套流程开发自己。
        </p>

        {oauthConfigured ? (
          <div className="flex flex-col items-start gap-3">
            <Button asChild className="h-11 px-5 text-body">
              <a href="/auth/login">
                <ShieldCheck className="h-3.5 w-3.5" />
                使用 GitHub 登录
              </a>
            </Button>
            <p className="text-label text-muted-foreground">
              公开构建中，控制台目前只对获授权的账号开放。
            </p>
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
      </main>
      <footer className="mx-auto flex w-full max-w-[560px] flex-wrap gap-x-5 pb-6 text-label text-muted-foreground">
        {[
          ["/privacy", "隐私政策"],
          ["/terms", "服务条款"],
          ["https://github.com/rararulab", "GitHub"],
        ].map(([href, label]) => (
          <a key={href} href={href} className="py-3 hover:text-foreground">
            {label}
          </a>
        ))}
      </footer>
    </div>
  );
}
