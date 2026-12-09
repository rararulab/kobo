import { Button } from "@/components/ui/button";

/** Placeholder rows until the first telemetry arrives. */
export function PageLoading() {
  return (
    <output
      aria-label="加载中"
      className="block animate-pulse divide-y divide-border rounded-2xl border border-surface-border bg-surface"
    >
      {["w-32", "w-44", "w-24"].map((w) => (
        <span key={w} className="flex items-center gap-3.5 px-5 py-4">
          <span className="h-8 w-8 rounded-lg bg-muted" />
          <span className="flex flex-col gap-2">
            <span className={`h-3.5 rounded-md bg-muted ${w}`} />
            <span className="h-3 w-56 rounded-md bg-muted" />
          </span>
        </span>
      ))}
    </output>
  );
}

/** No telemetry at all. */
export function PageError({ error, onRetry }: { error: string; onRetry: () => void }) {
  return (
    <div className="px-6 py-20 text-center">
      <h2 className="mb-1.5 text-body font-semibold">无法连接 Kobo 遥测</h2>
      <p className="mx-auto mb-4 max-w-[46ch] text-caption text-muted-foreground">
        {error}。请确认工作节点上的 <code className="font-mono">kobo serve</code> 正在运行，或检查
        Cloudflare Tunnel 状态。
      </p>
      <Button onClick={onRetry}>重新连接</Button>
    </div>
  );
}
