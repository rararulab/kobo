import { Street } from "@/components/street";
import { Lock } from "lucide-react";

interface LoginGateProps {
  oauthConfigured: boolean;
}

export function LoginGate({ oauthConfigured }: LoginGateProps) {
  return (
    <div className="site site-page">
      <main className="contents">
        <Street>
          <div className="site-wrap">
            <a className="site-brand" href="/">
              <svg viewBox="0 0 9.5 8" aria-hidden="true">
                <path fill="var(--paper)" d="M1 0h7.5v1.5H5.5v5h4V8H0V6.5h4v-5H1z" />
                <path fill="var(--lamp)" d="M4.3 3.55h.9v.9h-.9z" />
              </svg>
              Kobo 工房
            </a>

            <div className="site-words">
              <h1>
                <span>这座工厂，</span>
                <span>自己造自己。</span>
              </h1>
              <p className="site-lead">
                Kobo
                是一座会自我迭代的软件工厂。它自己发现问题，自己改代码、验证、上线，然后开始下一轮。
              </p>
              {oauthConfigured ? (
                <div className="site-enter">
                  <a className="site-cta" href="/auth/login">
                    使用 GitHub 登录
                  </a>
                  <p>公开构建中，控制台目前只对获授权的账号开放。</p>
                </div>
              ) : (
                <div className="flex flex-col gap-2.5">
                  <div className="flex items-center gap-2 text-caption font-medium text-[var(--lamp)]">
                    <Lock className="h-3.5 w-3.5" />
                    已锁定（默认拒绝访问）
                  </div>
                  <p className="text-label">
                    在这个 Cloudflare Worker 上配置好 GitHub OAuth 凭据之前，所有 API
                    端点都处于锁定状态：
                  </p>
                  <pre className="m-0 overflow-x-auto rounded border border-current p-2.5 font-mono text-micro">
                    {
                      "wrangler secret put GITHUB_CLIENT_ID\nwrangler secret put GITHUB_CLIENT_SECRET"
                    }
                  </pre>
                  <p className="text-micro">
                    回调地址：{" "}
                    <code className="font-mono">{`${window.location.origin}/auth/callback`}</code>
                  </p>
                </div>
              )}
            </div>
          </div>
        </Street>
      </main>
      <footer className="site-wrap">
        <nav className="site-links" aria-label="页脚">
          <a href="/privacy">隐私政策</a>
          <a href="/terms">服务条款</a>
          <a href="https://github.com/rararulab">GitHub</a>
        </nav>
      </footer>
    </div>
  );
}
