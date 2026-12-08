import { describe, expect, test } from "bun:test";
import { plainMessage, ticketRef } from "./plain-text";

describe("plainMessage", () => {
  // Texts as production stores them.
  const known: [string, string][] = [
    ["Live in production (REL-6)", "已上线 · REL-6"],
    ["Live in production (PR #14 merged: 9031a3a)", "已上线 · PR #14 · 9031a3a"],
    [
      "Human Gate GATE-5 rejected: Superseded: the GitHub issue is closed (done or replaced by Flux releases)",
      "已驳回：不再需要，GitHub issue 已关闭（已完成，或被 Flux 发布取代） · GATE-5",
    ],
    ["Human Gate GATE-7 approved: 先这样", "已批准：先这样 · GATE-7"],
    ["Waiting on Human Gate GATE-1 (billing_budget)", "等你决定 · GATE-1"],
    [
      "CI recovered: Deploy Web (Cloudflare Workers) green on main at f8496ae11c5e3d0c0cc630af943bd37f0e5568c1",
      "自动检查「Deploy Web (Cloudflare Workers)」已恢复 · main · f8496ae",
    ],
    [
      "GitHub Actions CI failed on main (Deploy Web (Cloudflare Workers))",
      "自动检查「Deploy Web (Cloudflare Workers)」没通过 · main",
    ],
    [
      "GitHub Actions CI failed on factory/META-T5 (Gate): https://github.com/x/y/actions/runs/1",
      "自动检查「Gate」没通过 · factory/META-T5 · https://github.com/x/y/actions/runs/1",
    ],
    ["Cancelled by @crrow", "@crrow 取消了"],
    ["Cancelled by @crrow: 不做了", "@crrow 取消了：不做了"],
    [
      "Daily cap reached for TRADER: 2000/2000c today (UTC); no new steps until tomorrow",
      "TRADER 今天的花费到上限了（$20 / $20），明天（UTC）继续",
    ],
    [
      "project P has no release command configured; set its deploy command (gitops_deploy_cmd) before P-T1 can go live",
      "P 还没设置发布命令（gitops_deploy_cmd），设置后 P-T1 才能上线",
    ],
    [
      "Soft budget threshold reached for P-T1 (ticket 300/200c, project 300/5000c); notifying human and continuing autonomously",
      "P-T1 超出预算，但会继续做：工单花了 $3 / $2，项目花了 $3 / $50",
    ],
    ["implementing", "开发中"],
  ];
  test.each(known)("%s", (text, plain) => {
    expect(plainMessage(text)).toBe(plain);
  });

  test("a decision keeps every fact: amounts, files, rounds", () => {
    expect(
      plainMessage(
        "Budget cap reached for META-T3 (ticket 14810/2000c, project 21020/30000c). Approve extra budget to continue.",
      ),
    ).toBe(
      "META-T3 的预算用完了：工单花了 $148.10 / $20，项目花了 $210.20 / $300。追加预算才能继续。",
    );
    expect(
      plainMessage("Protected gate/governance paths modified by feature ticket: a.sh, b.yml"),
    ).toBe("这个工单改了受保护的文件：a.sh, b.yml");
  });

  test("unknown text stays as it is", () => {
    for (const text of ["", "toString", "Drop the orders table?", "Live in production soon"]) {
      expect(plainMessage(text)).toBe(text);
    }
  });
});

test("ticketRef keeps the issue number a plain title drops", () => {
  expect(ticketRef({ id: "META-T3", title: "[GH#4] Labels" })).toBe("META-T3 · GH#4");
  expect(ticketRef({ id: "META-T1", title: "[p0] ci:Gate" })).toBe("META-T1");
});
