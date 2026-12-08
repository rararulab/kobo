import { issueNumberFromTitle } from "@/lib/console";
import { STAGE_LABELS, type Ticket, formatUsd, shortSha } from "@kobo/sdk";

const usd = (cents: string | undefined) => formatUsd(Number(cents));
/** ": note" in plain words, or nothing when there is no note. */
const tail = (note: string | undefined) => (note?.trim() ? `：${plainMessage(note)}` : "");

const FIXED: Record<string, string> = {
  "Start blueprint execution": "等待开工",
  "Execute time-boxed research and PoC": "准备限时调研",
  "Run Research-to-Unblock PoC": "先调研怎么解决",
  "Execute implementation pass": "准备开发",
  "Run deterministic verification suite inside sandbox": "准备自动验证",
  "Deterministic verification passed; advancing to independent review": "验证通过，准备评审",
  "Verify retry breaker tripped -> Research-to-Unblock": "多次验证没通过，先调研怎么解决",
  "Verification failed; returning to implementation": "验证没通过，退回开发",
  "Independent review approved; advancing to holdout gate": "评审通过，准备留出测试",
  "Review rejected; returning to implementation": "评审没通过，退回开发",
  "External holdout gate passed; advancing to GitOps release": "留出测试通过，准备发布",
  "Holdout failed; routed back for fix/research": "留出测试没通过，退回修改",
  "Dequeued into active blueprint stage": "开工了",
  "Research PoC passed; unblocked implementation": "调研有结果，继续开发",
  "Research breaker tripped; escalated to Human Gate": "多次调研没解决，等你决定",
  "Research PoC failed; will retry research round": "调研没有结果，再试一轮",
  "Budget exceeded after implementation pass": "开发后超出预算",
  "Implementation failed": "开发没成功",
  "Candidate produced; advancing to deterministic verification": "代码写好了，准备自动验证",
  "Released via GitOps and verified live": "已发布并确认上线",
  "Release retry breaker tripped -> Research-to-Unblock": "多次发布没成功，先调研怎么解决",
  "Release rejected; returned to implementation": "发布没成功，退回开发",
  "Founder authorized protected path": "你同意了修改受保护的文件",
  "Rollback hook failed": "自动撤回没成功",
  "GitOps deployment failed": "发布失败",
  "GitOps reconciliation verified": "已确认上线",
  "Superseded: the GitHub issue is closed (done or replaced by Flux releases)":
    "不再需要，GitHub issue 已关闭（已完成，或被 Flux 发布取代）",
};

/** Messages Kobo writes to the ledger with details in them. Every detail stays in the Chinese. */
const PATTERNS: [RegExp, (...m: string[]) => string][] = [
  [/^Live in production \(PR #(\d+) merged: (\w+)\)$/, (pr, sha) => `已上线 · PR #${pr} · ${sha}`],
  [/^Live in production \((REL-\d+)\)$/, (rel) => `已上线 · ${rel}`],
  [/^Waiting on Human Gate (\S+) \(\w+\)$/, (id) => `等你决定 · ${id}`],
  [/^Waiting on plan approval (\S+)$/, (id) => `等你确认计划 · ${id}`],
  [/^Human Gate (\S+) approved: (.*)$/s, (id, note) => `已批准${tail(note)} · ${id}`],
  [/^Human Gate (\S+) rejected: (.*)$/s, (id, note) => `已驳回${tail(note)} · ${id}`],
  [/^Plan (\S+) approved: (.*)$/s, (id, note) => `计划已批准${tail(note)} · ${id}`],
  [/^Plan (\S+) rejected: (.*)$/s, (id, note) => `计划已驳回${tail(note)} · ${id}`],
  [/^Cancelled by @([^\s:]+)(?:: (.*))?$/s, (who, note) => `@${who} 取消了${tail(note)}`],
  [/^Retry by @([^\s:]+)(?:: (.*))?$/s, (who, note) => `@${who} 要求重做${tail(note)}`],
  [/^Research (\S+) succeeded; resume implementation$/, (id) => `调研有结果，继续开发 · ${id}`],
  [
    /^CI recovered: (.+) green on (\S+) at (\w+)$/,
    (wf, branch, sha) => `自动检查「${wf}」已恢复 · ${branch} · ${shortSha(sha)}`,
  ],
  [
    /^GitHub Actions CI failed on (\S+) \((.+)\)(?:: (https?:\S+))?$/,
    (branch, wf, url) => `自动检查「${wf}」没通过 · ${branch}${url ? ` · ${url}` : ""}`,
  ],
  [
    /^Auto-rollback on P0 \((.+)\): (\S*) -> (\S*)$/,
    (what, from, to) => `出了严重问题（${what}），已自动撤回：${shortSha(from)} → ${shortSha(to)}`,
  ],
  [
    /^Budget cap reached for (\S+) \(ticket (\d+)\/(\d+)c, project (\d+)\/(\d+)c\)\. Approve extra budget to continue\.$/,
    (id, t, tCap, p, pCap) =>
      `${id} 的预算用完了：工单花了 ${usd(t)} / ${usd(tCap)}，项目花了 ${usd(p)} / ${usd(pCap)}。追加预算才能继续。`,
  ],
  [
    /^Soft budget threshold reached for (\S+) \(ticket (\d+)\/(\d+)c, project (\d+)\/(\d+)c\); notifying human and continuing autonomously$/,
    (id, t, tCap, p, pCap) =>
      `${id} 超出预算，但会继续做：工单花了 ${usd(t)} / ${usd(tCap)}，项目花了 ${usd(p)} / ${usd(pCap)}`,
  ],
  [
    /^Daily cap reached for (\S+): (\d+)\/(\d+)c today \(UTC\); no new steps until tomorrow$/,
    (id, spent, cap) => `${id} 今天的花费到上限了（${usd(spent)} / ${usd(cap)}），明天（UTC）继续`,
  ],
  [
    /^project (\S+) has no release command configured; set its deploy command \(gitops_deploy_cmd\) before (\S+) can go live$/,
    (p, id) => `${p} 还没设置发布命令（gitops_deploy_cmd），设置后 ${id} 才能上线`,
  ],
  [
    /^Protected gate\/governance paths modified by \w+ ticket: (.+)$/s,
    (paths) => `这个工单改了受保护的文件：${paths}`,
  ],
  [/^Founder authorized protected path (.+)$/s, (paths) => `你同意了修改受保护的文件：${paths}`],
  [
    /^Research exhausted (\d+) rounds for (\S+)\. Review ADR (.*)\.$/s,
    (n, id, adr) => `${id} 调研了 ${n} 轮还没解决。调研记录：${adr}`,
  ],
  [/^Filed (\d+) deduplicated kobo:proposal friction issue\(s\)$/, (n) => `提了 ${n} 个改进建议`],
];

/** A known system message in plain Chinese; any other text (people's notes included) as it is. */
export function plainMessage(text: string): string {
  const t = text.trim();
  if (Object.hasOwn(FIXED, t)) return FIXED[t] ?? text;
  if (Object.hasOwn(STAGE_LABELS, t)) return STAGE_LABELS[t as keyof typeof STAGE_LABELS];
  for (const [re, say] of PATTERNS) {
    const m = re.exec(t);
    if (m) return say(...m.slice(1));
  }
  return text;
}

/** "META-T3 · GH#4": the ids a plain title leaves out, for the small gray line. */
export function ticketRef(t: Pick<Ticket, "id" | "title">): string {
  const issue = issueNumberFromTitle(t.title);
  return issue ? `${t.id} · GH#${issue}` : t.id;
}
