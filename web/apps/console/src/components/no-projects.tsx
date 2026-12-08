import { Button } from "@/components/ui/button";
import { projectAdoptCommand } from "@kobo/sdk";
import { Copy } from "lucide-react";
import { useState } from "react";

/** Zero projects. Adopting clones a repo and opens PRs, so it is a command, not an API call. */
export function NoProjects({ inCluster }: { inCluster: boolean }) {
  const [copied, setCopied] = useState(false);
  const cmd = projectAdoptCommand(inCluster);
  return (
    <div className="rounded-2xl border border-surface-border bg-surface px-6 py-16 text-center">
      <p className="mb-1 text-body font-medium text-foreground">还没有项目</p>
      <p className="mb-4 text-label text-muted-foreground">
        {inCluster ? "在能用 kubectl 的电脑上" : "在运行 Kobo 的电脑上"}
        运行下面的命令，把 owner/repo 换成你的 GitHub 仓库。项目出现后就能提新需求。
      </p>
      <code className="mx-auto mb-4 block w-fit max-w-full rounded-lg bg-[var(--seg-track)] px-3 py-2 text-left font-mono text-caption text-foreground [overflow-wrap:anywhere]">
        {cmd}
      </code>
      <Button
        onClick={() => {
          void navigator.clipboard?.writeText(cmd).then(() => setCopied(true));
        }}
      >
        <Copy className="h-4 w-4" />
        {copied ? "已复制" : "复制命令"}
      </Button>
    </div>
  );
}
