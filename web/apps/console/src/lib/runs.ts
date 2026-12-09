import { type ParsedRunRecord, type RunStep, type RunStepRow, agentDisplayName } from "@kobo/sdk";

export interface RunStory {
  /** The kind of work, "开发". */
  what: string;
  /** The agent's name, "" for a plain command. */
  who: string;
  /** How it went, "没登录". */
  outcome: string;
  tone: "live" | "warn" | "danger" | "idle";
  /** What the agent said at the end, or the line that explains a failure. */
  detail: string;
  /** `detail` is the agent's own words (Markdown). */
  said: boolean;
  /** The agent could not start work at all, so the ticket is not to blame. */
  unavailable: boolean;
}

const WHAT: Record<string, string> = {
  impl: "开发",
  verify: "验证",
  review: "评审",
  research: "调研",
  holdout: "验收",
  release: "上线",
  rollback: "回滚",
  plan: "拆分需求",
  self: "自我升级",
};

export function runWhat(runId: string): string {
  if (runId.endsWith("-base-red")) return "旧代码对照";
  return WHAT[runId.split("-")[0] ?? ""] ?? "运行";
}

/** "Claude" from `impl-META-T3-2-try1-claude-impl`. */
export function runWho(runId: string): string {
  const kind = runId.match(/-try\d+-([a-z0-9]+)/i)?.[1];
  return kind ? agentDisplayName({ id: kind, kind: kind as never }) : "";
}

const UNAVAILABLE: [RegExp, string][] = [
  [
    /not logged in|unauthorized|authentication|api key|access token|sign in again|auth method/i,
    "没登录",
  ],
  [/quota|usage limit|billing|payment is past due/i, "额度用完"],
  [/too many requests|rate.?limit|resource_exhausted|overloaded|\b429\b/i, "被限流"],
  [/command not found|execvp\(\) of/i, "没安装"],
];

const EXIT: Record<number, string> = { 124: "超时", 127: "没启动起来", [-1]: "中断了" };

/** Claude's closing words from its JSON envelope, whose start may be cut off. Null for other output. */
export function finalWords(stdout: string): string | null {
  if (!/"(total_cost_usd|duration_api_ms|session_id|uuid)":/.test(stdout)) return null;
  const m = stdout.match(/"result":("(?:[^"\\]|\\.)*")/);
  if (!m?.[1]) return null;
  try {
    return JSON.parse(m[1]) as string;
  } catch {
    return null;
  }
}

function tellingLine(text: string): string {
  const lines = text
    .split("\n")
    .map((l) => l.trim())
    .filter((l) => l && !l.startsWith("{"));
  // The first error is the cause; what follows is often only a summary of it.
  return (
    lines.find((l) => /\berror:/i.test(l)) ??
    lines.find((l) => /error|fail|panic|错误|失败/i.test(l)) ??
    lines.at(-1) ??
    ""
  );
}

export function describeRun(
  run: Pick<ParsedRunRecord, "run_id" | "exit_code" | "stdout" | "stderr">,
): RunStory {
  const said = finalWords(run.stdout);
  const base = { what: runWhat(run.run_id), who: runWho(run.run_id), unavailable: false };
  const tell = (outcome: string, tone: RunStory["tone"], detail = said ?? ""): RunStory => ({
    ...base,
    outcome,
    tone,
    detail,
    said: said !== null && detail === said,
  });
  const code = run.exit_code;
  if (code === null) return tell("只有日志", "idle");
  // Red-Green check: the new test has to fail on the old code.
  if (run.run_id.endsWith("-base-red")) {
    return code === 0
      ? tell("测试没抓到问题", "warn", "新测试在旧代码上也能通过，说明它没测到这次的改动。")
      : tell("符合预期", "live", "新测试在旧代码上失败，说明它确实测到了这次的改动。");
  }
  if (code === 0) {
    const verdict = (said ?? run.stdout).match(
      /^.*KOBO_(?:VERDICT: REJECT|RESEARCH: BLOCKED)(.*)$/m,
    );
    if (!verdict) return tell("完成", "live");
    const line = verdict[1]?.trim() ?? "";
    return tell(base.what === "调研" ? "卡住了" : "没通过", "warn", said ?? line);
  }
  const why = said || tellingLine(run.stderr) || tellingLine(run.stdout);
  if (base.who) {
    const text = `${said ?? run.stdout.slice(-1000)}\n${run.stderr}`;
    const hit = UNAVAILABLE.find(([re]) => re.test(text));
    // A long answer that mentions "billing" is about the work, not about the agent.
    if (hit && (said ?? "").length < 400) {
      return { ...tell(hit[1], "danger", why), unavailable: true };
    }
  }
  return tell(EXIT[code] ?? "失败", "danger", why);
}

export interface RunGroup {
  /** Newest first. */
  runs: ParsedRunRecord[];
  story: RunStory;
}

/**
 * The same failure over and over is one row, at its newest place: an agent that cannot work fails
 * every ticket alike, anything else belongs to its ticket.
 */
export function groupRuns(runs: readonly ParsedRunRecord[]): RunGroup[] {
  const groups = new Map<string, RunGroup>();
  for (const run of runs) {
    const story = describeRun(run);
    const key =
      story.tone !== "danger"
        ? run.run_id
        : story.unavailable
          ? `${story.who} ${story.outcome}`
          : `${run.ticket_id} ${story.what} ${story.who} ${story.outcome} ${story.detail}`;
    const group = groups.get(key);
    if (group) group.runs.push(run);
    else groups.set(key, { runs: [run], story });
  }
  return [...groups.values()];
}

export interface ToolCall {
  seq: number;
  label: string;
  text: string;
  output: string;
  failed: boolean;
  sub: boolean;
}

export type SessionBlock =
  | { kind: "text"; seq: number; text: string }
  | { kind: "tools"; seq: number; calls: ToolCall[] };

const TOOL: Record<string, string> = {
  Read: "读文件",
  Edit: "改文件",
  MultiEdit: "改文件",
  NotebookEdit: "改文件",
  Write: "写文件",
  Bash: "运行命令",
  Grep: "搜索代码",
  Glob: "找文件",
  WebFetch: "读网页",
  WebSearch: "上网搜索",
  Task: "分派子任务",
  Agent: "分派子任务",
  TodoWrite: "列计划",
  Skill: "用技能",
};

/** What the agent said, with the tool calls in between gathered into one block. */
export function sessionBlocks(rows: readonly RunStepRow[]): SessionBlock[] {
  const blocks: SessionBlock[] = [];
  const open = new Map<string, ToolCall>();
  for (const { seq, step } of rows) {
    if (step.kind === "output") {
      const call = open.get(step.id);
      if (call) {
        call.output = step.text;
        call.failed = step.failed;
      }
      continue;
    }
    if (step.kind === "text" && !step.sub) {
      blocks.push({ kind: "text", seq, text: step.text });
      continue;
    }
    const call: ToolCall = {
      seq,
      label: stepLabel(step),
      text: step.text,
      output: "",
      failed: false,
      sub: step.sub,
    };
    if (step.kind === "tool") open.set(step.id, call);
    const last = blocks.at(-1);
    if (last?.kind === "tools") last.calls.push(call);
    else blocks.push({ kind: "tools", seq, calls: [call] });
  }
  return blocks;
}

function stepLabel(step: RunStep): string {
  if (step.kind === "thinking") return "思考";
  if (step.kind === "text") return "说明";
  return TOOL[step.name] ?? step.name;
}

/** "读文件 3 次，运行命令 2 次" */
export function summarizeCalls(calls: readonly ToolCall[]): string {
  const counts = new Map<string, number>();
  for (const c of calls) counts.set(c.label, (counts.get(c.label) ?? 0) + 1);
  return [...counts].map(([label, n]) => `${label} ${n} 次`).join("，");
}
