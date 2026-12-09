import { expect, test } from "bun:test";
import type { ParsedRunRecord, RunStep } from "@kobo/sdk";
import { describeRun, groupRuns, sessionBlocks, summarizeCalls } from "./runs";

const run = (run_id: string, exit_code: number | null, stdout = "", stderr = "") =>
  ({
    run_id,
    exit_code,
    stdout,
    stderr,
    ticket_id: run_id.match(/META-T\d+/)?.[0] ?? "",
  }) as ParsedRunRecord;
// The start of the envelope is cut off, as in the telemetry.
const says = (text: string) =>
  `s":1},"total_cost_usd":0,"result":${JSON.stringify(text)},"uuid":"x"}`;

test("a run reads as what happened, not as an exit code", () => {
  const impl = "impl-META-T3-2-try1-claude-impl";
  expect(describeRun(run(impl, 1, says("Not logged in · Please run /login")))).toMatchObject({
    what: "开发",
    who: "Claude",
    outcome: "没登录",
    unavailable: true,
  });
  expect(describeRun(run(impl, 0, says('改好了 "x"\n通过')))).toMatchObject({
    outcome: "完成",
    detail: '改好了 "x"\n通过',
    said: true,
  });
  expect(describeRun(run("verify-META-T3-2", 124)).outcome).toBe("超时");
  expect(describeRun(run("verify-META-T3-2", 1, "", "a\nerror: boom\nbye"))).toMatchObject({
    who: "",
    outcome: "失败",
    detail: "error: boom",
  });
  expect(
    describeRun(run("review-META-T3-2-try1-claude-plan", 0, says("bad\nKOBO_VERDICT: REJECT x")))
      .outcome,
  ).toBe("没通过");
  expect(describeRun(run("verify-META-T3-2-base-red", 1)).tone).toBe("live");
});

test("an agent that is down is one row across tickets, other failures stay with their ticket", () => {
  const down = says("Not logged in");
  const groups = groupRuns([
    run("impl-META-T1-2-try1-claude-impl", 1, down),
    run("impl-META-T1-2-try2-codex-impl", 1, "", "sign in again"),
    run("impl-META-T2-1-try1-claude-impl", 1, down),
    run("verify-META-T1-1", 1, "", "error: a"),
    run("verify-META-T2-1", 1, "", "error: a"),
  ]);
  expect(groups.map((g) => g.runs.length)).toEqual([2, 1, 1, 1]);
});

test("tool calls between two messages are one block, with their output", () => {
  const step = (s: Partial<RunStep>, seq: number) => ({
    seq,
    at: 0,
    step: { kind: "text", id: "", name: "", text: "", failed: false, sub: false, ...s } as RunStep,
  });
  const blocks = sessionBlocks([
    step({ text: "先看看" }, 1),
    step({ kind: "tool", id: "a", name: "Read", text: "a.zig" }, 2),
    step({ kind: "tool", id: "b", name: "Bash", text: "ls" }, 3),
    step({ kind: "output", id: "b", text: "nope", failed: true }, 4),
    step({ kind: "output", id: "a", text: "const" }, 5),
    step({ text: "子任务的话", sub: true }, 6),
    step({ text: "好了" }, 7),
  ]);
  expect(blocks.map((b) => b.kind)).toEqual(["text", "tools", "text"]);
  const tools = blocks[1];
  if (tools?.kind !== "tools") throw new Error("no tools");
  expect(tools.calls[1]).toMatchObject({ label: "运行命令", output: "nope", failed: true });
  expect(summarizeCalls(tools.calls)).toBe("读文件 1 次，运行命令 1 次，说明 1 次");
});
