import { Button } from "@/components/ui/button";
import { Lock, ShieldCheck } from "lucide-react";

interface LoginGateProps {
  oauthConfigured: boolean;
}

export function LoginGate({ oauthConfigured }: LoginGateProps) {
  return (
    <div className="grid min-h-screen place-items-center bg-app-shell px-4 text-foreground">
      <div className="w-full max-w-sm rounded-xl border-[0.5px] border-surface-border bg-surface p-6 shadow-[var(--floating-shadow)]">
        <div className="mb-4 flex items-center gap-3">
          <span className="grid h-8 w-8 place-items-center rounded-lg bg-primary text-label font-bold text-primary-foreground shadow-[var(--surface-shadow)]">
            工
          </span>
          <div>
            <h1 className="text-sm font-semibold leading-tight">Kobo Mission Control</h1>
            <p className="font-mono text-[11px] text-muted-foreground">Protected Control Plane</p>
          </div>
        </div>

        {oauthConfigured ? (
          <div className="flex flex-col gap-3">
            <p className="text-xs text-muted-foreground">
              Sign in with an authorized GitHub account to access live factory pipelines, agent
              gateways, and execution receipts.
            </p>
            <Button asChild className="w-full">
              <a href="/auth/login">
                <ShieldCheck className="h-3.5 w-3.5" />
                Sign in with GitHub
              </a>
            </Button>
          </div>
        ) : (
          <div className="flex flex-col gap-2.5">
            <div className="flex items-center gap-2 text-xs font-medium text-[var(--state-warn)]">
              <Lock className="h-3.5 w-3.5" />
              Fail-Closed Lockdown Active
            </div>
            <p className="text-xs text-muted-foreground">
              All API endpoints are locked until GitHub OAuth credentials are configured on this
              Cloudflare Worker:
            </p>
            <pre className="m-0 overflow-x-auto rounded border border-border bg-[var(--code-bg)] p-2.5 font-mono text-[11px] text-muted-foreground">
              {"wrangler secret put GITHUB_CLIENT_ID\nwrangler secret put GITHUB_CLIENT_SECRET"}
            </pre>
            <p className="text-[11px] text-muted-foreground">
              Callback URL:{" "}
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
