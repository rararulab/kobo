#!/usr/bin/env node
/**
 * Magpie-inspired UI Visual Preview & Playwright Smoke Holdout for @kobo/console.
 * Serves the built Vite bundle with a deterministic mocked Kobo telemetry snapshot,
 * runs strict DOM/console/readability assertions across all major views, and saves
 * high-DPI dark + light screenshots for PR visual review.
 */
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, "..", "..");
const distDir = path.join(repoRoot, "web", "apps", "console", "dist");
const outDir = path.join(repoRoot, "artifacts", "ui-preview");

if (!fs.existsSync(path.join(distDir, "index.html"))) {
  console.error(`[ui-preview] Missing built console dist at ${distDir}. Run 'cd web && bun run build' first.`);
  process.exit(1);
}

const nowSec = Math.floor(Date.now() / 1000);

function profile(id, kind, unavailable_reason = "") {
  return {
    id,
    kind,
    bin: kind,
    model: "auto",
    approval_mode: "auto",
    print_timeout: "10m",
    cooldown_secs: 300,
    cooldown_until: 0,
    unavailable_reason,
    enabled: true,
  };
}

/** `kobo agent status --save` as k8s sees it without RBAC to read secrets. */
function connectEntry(id, kind, over = {}) {
  return {
    id,
    kind,
    bin: kind,
    binary: true,
    secret_name: `kobo-agent-${id}`,
    secret: "unknown",
    home: "agent-home",
    home_login: null,
    credentials: "unknown",
    state: "unknown",
    ...over,
  };
}

const MOCK_TELEMETRY = {
  node: { name: "local-rara", timestamp: nowSec, state_dir: ".factory" },
  ledger: {
    version: 1,
    projects: [
      {
        id: "META",
        name: "Kobo Factory",
        description: "把需求变成上线的软件",
        repo_path: ".",
        active_sha: "a8a9b6f1234567",
        previous_good_sha: "cd0b2a59876543",
        budget_cents: 5000,
        spent_cents: 640,
        verify_cmd: "zig build check",
        holdout_cmd: "./holdout/verify.sh",
        cloud_target: "cloudflare-workers",
      },
    ],
    tickets: [
      {
        id: "META-T1",
        project_id: "META",
        title: "[p0] ci:Kobo CI & Architectural Gate deterministic barrier fix",
        brief: "Replace wall-clock sleep in src/runtime/pool.zig with deterministic rendezvous barriers.",
        kind: "incident",
        stage: "live",
        priority: 0,
        budget_cents: 500,
        spent_cents: 80,
        verify_retries: 0,
        research_rounds: 0,
        candidate_sha: "097a18f1111111",
        verified_sha: "097a18f1111111",
        reviewed_sha: "097a18f1111111",
        holdout_sha: "097a18f1111111",
      },
      {
        id: "META-T3",
        project_id: "META",
        title: "[GH#4] Magpie-style GitHub Issue lifecycle, pre-pull & SHA-dedup self-upgrade",
        brief: "## Goals\n- Transition GitHub labels (`kobo:in-progress` -> `kobo:pr-open` -> `kobo:done`)\n- Skip redundant rebuilds when `HEAD == last_good_sha`",
        kind: "feature",
        stage: "implementing",
        priority: 1,
        budget_cents: 1000,
        spent_cents: 190,
        verify_retries: 1,
        research_rounds: 0,
        candidate_sha: "dc5ce339cf1f50",
        verified_sha: "",
        reviewed_sha: "",
        holdout_sha: "",
      },
      {
        id: "META-T5",
        project_id: "META",
        title: "[GH#8] Autonomous Production CD: Cloudflare Workers deploy + rollback",
        brief: "Deploy web/apps/worker on push to main with post-deploy smoke probes and automatic wrangler rollback.",
        kind: "feature",
        stage: "reviewing",
        priority: 1,
        budget_cents: 1000,
        spent_cents: 220,
        verify_retries: 0,
        research_rounds: 0,
        candidate_sha: "cd0b2a58888888",
        verified_sha: "cd0b2a58888888",
        reviewed_sha: "",
        holdout_sha: "",
      },
      {
        id: "META-T6",
        project_id: "META",
        title: "Provision production Cloudflare KV namespace for venture billing",
        brief: "Requires founder approval before binding paid KV storage.",
        kind: "bootstrap",
        stage: "waiting_human",
        priority: 2,
        budget_cents: 400,
        spent_cents: 30,
        verify_retries: 0,
        research_rounds: 1,
        candidate_sha: "",
        verified_sha: "",
        reviewed_sha: "",
        holdout_sha: "",
      },
    ],
    gates: [
      {
        id: "GATE-1",
        project_id: "META",
        ticket_id: "META-T6",
        category: "compliance_security",
        prompt: "Protected governance path modified: .github/workflows/deploy-web.yml",
        status: "pending",
        resolution_note: "",
      },
    ],
    incidents: [],
    research: [],
    knowledge: [],
    releases: [
      // An old incident under a newer delivery: the overview must not headline it.
      {
        release_id: "REL-0",
        project_id: "META",
        ticket_id: "META-T1",
        candidate_sha: "0aa1b2c3333333",
        active_sha: "cd0b2a59876543",
        status: "rollback_failed",
        note: "Rollback hook failed",
        created_at: nowSec - 3 * 86400,
      },
      {
        release_id: "REL-1",
        project_id: "META",
        ticket_id: "META-T1",
        candidate_sha: "097a18f1111111",
        active_sha: "097a18f1111111",
        status: "released",
        note: "",
        created_at: nowSec - 86400,
      },
    ],
  },
  gateway: {
    version: 1,
    // Like production: agy unsupported on k8s, claude not logged in, gemini with a stale
    // "missing" reason although the image has it, and one connected codex.
    profiles: [
      profile("agy-impl", "agy", "missing: agent binary not found"),
      profile("agy-plan", "agy", "missing: agent binary not found"),
      profile("gemini-plan", "gemini", "missing: agent binary not found"),
      profile("codex-impl", "codex"),
      profile("claude-impl", "claude", "auth: Not logged in"),
    ],
    groups: [
      {
        name: "implement",
        strategy: "failover",
        cursor: 0,
        members: ["agy-impl", "codex-impl", "claude-impl"],
      },
      { name: "review", strategy: "failover", cursor: 0, members: ["agy-plan", "gemini-plan", "codex-impl"] },
    ],
  },
  agent_connect: {
    checked_at: nowSec - 600,
    in_cluster: true,
    shared_secret: "kobo-agent-env",
    profiles: [
      connectEntry("agy-impl", "agy", { binary: false, state: "unconnected" }),
      connectEntry("agy-plan", "agy", { binary: false, state: "unconnected" }),
      connectEntry("gemini-plan", "gemini"),
      connectEntry("codex-impl", "codex", { set_keys: ["CODEX_API_KEY"], state: "connected", credentials: "secret", secret: "present" }),
      connectEntry("claude-impl", "claude"),
    ],
  },
  self_upgrade: {
    consecutive_failures: 0,
    frozen: false,
    upgrades_succeeded: 4,
    upgrades_rolled_back: 0,
    last_good_sha: "a8a9b6f1234567",
  },
  events: [
    {
      seq: 164,
      timestamp: nowSec - 90,
      kind: "blueprint.verified",
      actor: "verifier",
      project_id: "META",
      entity_id: "META-T5",
      message: "zig build check & bun run check passed (0 violations)",
    },
    {
      seq: 165,
      timestamp: nowSec - 30,
      kind: "human_gate.opened",
      actor: "orchestrator",
      project_id: "META",
      entity_id: "META-T6",
      message: "Waiting on Founder decision for GATE-1 (compliance_security)",
    },
  ],
  usage: [
    {
      timestamp: nowSec - 3600,
      run_id: "impl-META-T3-40",
      group: "implement",
      profile_id: "claude-impl",
      agent_kind: "claude",
      model: "opus",
      attempt: 1,
      exit_code: 1,
      passed: false,
      rate_limited: false,
      duration_ms: 1200,
      receipt_path: ".factory/runs/impl-META-T3-40.json",
    },
    {
      timestamp: nowSec - 120,
      run_id: "impl-META-T3-41",
      group: "implement",
      profile_id: "codex-impl",
      agent_kind: "codex",
      model: "gpt-5.4",
      attempt: 1,
      exit_code: 0,
      passed: true,
      rate_limited: false,
      duration_ms: 42800,
      receipt_path: ".factory/runs/impl-META-T3-41.json",
    },
    {
      timestamp: nowSec - 60,
      run_id: "verify-META-T5-42",
      group: "review",
      profile_id: "codex-impl",
      agent_kind: "codex",
      model: "gpt-5.4",
      attempt: 1,
      exit_code: 0,
      passed: true,
      rate_limited: false,
      duration_ms: 11200,
      receipt_path: ".factory/runs/verify-META-T5-42.json",
    },
  ],
  active_runs: [
    {
      run_id: "impl-META-T3-43",
      command: "agy -p Implement ticket META-T3",
      started_at: nowSec - 84,
      elapsed_ms: 84000,
      stdout_tail: "Editing src/engine/github.zig...\nRunning zig build test...",
      stderr_tail: "",
    },
  ],
  runs: [
    {
      run_id: "verify-META-T3-41",
      command: "zig build check",
      exit_code: 0,
      duration_ms: 8420,
      stdout: "\u001b[32m[arch-lint] PASSED: 34 files, 390 functions verified, 0 violations\u001b[0m\nAll 36 unit & DST tests passed.",
      stderr: "",
      file_name: "verify-META-T3-41.json",
      size_bytes: 512,
    },
    {
      run_id: "verify-META-T5-42",
      command: "cd web && bun run check",
      exit_code: 0,
      duration_ms: 2150,
      stdout: "\u001b[32m16 pass, 0 fail (64 expect() calls)\u001b[0m\nVite production build complete.",
      stderr: "",
      file_name: "verify-META-T5-42.json",
      size_bytes: 420,
    },
  ],
  receipts: [],
  leases: [],
  intake_jobs: [
    {
      id: 2,
      project_id: "META",
      requirement: "自动化生产部署：推送后自动上线，失败自动回滚\n细节见 GH#8",
      actor: "founder",
      status: "done",
      result: "META-T3,META-T5",
      created_at: nowSec - 7200,
    },
    {
      id: 1,
      project_id: "META",
      requirement: "修好 CI 里不稳定的等待",
      actor: "founder",
      status: "done",
      result: "META-T1",
      created_at: nowSec - 172800,
    },
  ],
};

// Older than the snapshot's newest requests: only the per-project list and the counts know it.
const OLDER_JOB = {
  id: 0,
  project_id: "META",
  requirement: "搭好第一版控制台",
  actor: "founder",
  status: "failed",
  result: "PlannerAgentFailed",
  created_at: nowSec - 30 * 86400,
};
MOCK_TELEMETRY.requirements = [{ project_id: "META", total: 3, done: 1, planning: 0 }];

const MIME = {
  ".html": "text/html; charset=utf-8",
  ".js": "application/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".svg": "image/svg+xml",
  ".png": "image/png",
  ".json": "application/json; charset=utf-8",
};

function startServer() {
  return new Promise((resolve) => {
    const server = http.createServer((req, res) => {
      const urlPath = (req.url || "/").split("?")[0];
      if (urlPath === "/auth/me") {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(
          JSON.stringify({
            authenticated: true,
            oauth_configured: true,
            mode: "github-oauth",
            user: { login: "crrow", name: "Founder", avatar_url: "" },
          }),
        );
        return;
      }
      if (urlPath === "/api/v1/nodes") {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ nodes: [{ name: "local-rara", timestamp: nowSec }] }));
        return;
      }
      if (urlPath === "/api/v1/stream") {
        // Server-sent events: hold the connection open with a heartbeat, like the real API.
        res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache" });
        res.write(": ok\n\n");
        return;
      }
      if (urlPath === "/api/v1/intake") {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ jobs: [...MOCK_TELEMETRY.intake_jobs, OLDER_JOB] }));
        return;
      }
      if (urlPath === "/api/v1/telemetry") {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify(MOCK_TELEMETRY));
        return;
      }

      const rel = urlPath === "/" ? "index.html" : urlPath.replace(/^\/+/, "");
      const target = path.join(distDir, rel);
      const file = fs.existsSync(target) && fs.statSync(target).isFile() ? target : path.join(distDir, "index.html");
      const ext = path.extname(file);
      res.writeHead(200, { "content-type": MIME[ext] || "application/octet-stream" });
      fs.createReadStream(file).pipe(res);
    });
    server.listen(0, "127.0.0.1", () => {
      const addr = server.address();
      resolve({ server, port: typeof addr === "object" && addr ? addr.port : 0 });
    });
  });
}

async function main() {
  const { chromium } = await import("playwright");
  fs.mkdirSync(outDir, { recursive: true });
  const { server, port } = await startServer();
  const baseUrl = `http://127.0.0.1:${port}`;
  const errors = [];

  const browser = await chromium.launch({ headless: true });
  try {
    const ctx = await browser.newContext({ viewport: { width: 1440, height: 900 }, deviceScaleFactor: 2 });
    const page = await ctx.newPage();
    page.on("pageerror", (err) => errors.push(`pageerror: ${err.message}`));
    page.on("console", (msg) => {
      if (msg.type() === "error") errors.push(`console.error: ${msg.text()}`);
    });

    await page.goto(baseUrl, { waitUntil: "networkidle" });
    // The landing page is the projects overview: live strip, one row per project.
    await page.getByText("实时 · 工厂正在做什么").waitFor({ timeout: 10000 });
    await page.getByText("Kobo Factory", { exact: true }).first().waitFor({ timeout: 5000 });
    await page.getByText("3 个需求，1 个已完成").waitFor({ timeout: 5000 });
    await page.getByText("把需求变成上线的软件").waitFor({ timeout: 5000 });
    await page.getByText("可用智能体", { exact: true }).waitFor({ timeout: 5000 });
    await page.getByRole("button", { name: /待你处理 1/ }).waitFor({ timeout: 5000 });
    await page.getByText(/上线了/).first().waitFor({ timeout: 5000 });

    const assertCleanDom = async (label) => {
      const text = await page.locator("body").innerText();
      if (text.includes('"stdout":') || text.includes('"run_id":')) {
        throw new Error(`[${label}] Raw escaped JSON leaked into visible UI text`);
      }
      if (text.includes("\u001b[")) {
        throw new Error(`[${label}] Unstripped ANSI escape sequence leaked into visible UI text`);
      }
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
      if (overflow > 2) {
        throw new Error(`[${label}] Horizontal document overflow detected (${overflow}px)`);
      }
    };

    await assertCleanDom("overview-light");
    await page.screenshot({ path: path.join(outDir, "overview-light.png") });

    // A project row opens its detail: requirements, each with its tickets by stage.
    await page.getByText("Kobo Factory", { exact: true }).first().click();
    await page.getByText("自动化生产部署：推送后自动上线，失败自动回滚").first().waitFor({ timeout: 5000 });
    await page.getByText("搭好第一版控制台").waitFor({ timeout: 5000 });
    await page.getByRole("button", { name: "把需求变成上线的软件" }).click();
    await page.getByRole("textbox", { name: "项目介绍" }).waitFor({ timeout: 5000 });
    await page.getByRole("button", { name: "取消" }).click();
    await assertCleanDom("project-detail-light");
    await page.screenshot({ path: path.join(outDir, "project-detail-light.png"), fullPage: true });

    // The ticket list is the secondary 工单 tab.
    await page.getByRole("button", { name: "工单", exact: true }).first().click();
    await page.getByText("META-T3").first().waitFor({ timeout: 5000 });
    await assertCleanDom("board-dark");
    await page.screenshot({ path: path.join(outDir, "board-dark.png") });

    // Open Split Ticket Detail for META-T3 & verify parsed STDOUT (ANSI stripped)
    await page.getByText("META-T3").first().click();
    await page.getByText("[arch-lint] PASSED").waitFor({ timeout: 5000 });
    await assertCleanDom("ticket-detail-dark");
    await page.screenshot({ path: path.join(outDir, "ticket-detail-dark.png") });

    // Return to Board, toggle Light theme
    await page.getByRole("button", { name: "工单", exact: true }).first().click();
    await page.getByRole("button", { name: "切换主题" }).click();
    await assertCleanDom("board-light");
    await page.screenshot({ path: path.join(outDir, "board-light.png") });
    await page.getByRole("button", { name: "总览", exact: true }).first().click();
    await page.getByText("实时 · 工厂正在做什么").waitFor({ timeout: 5000 });
    await assertCleanDom("overview-dark");
    await page.screenshot({ path: path.join(outDir, "overview-dark.png") });
    await page.getByRole("button", { name: "项目", exact: true }).first().click();
    await page.getByText("每日 不限").first().waitFor({ timeout: 5000 });
    await page.screenshot({ path: path.join(outDir, "projects-dark.png") });
    await page.getByRole("button", { name: "切换主题" }).click();

    // Check Agents & Runtimes view
    await page.getByRole("button", { name: "智能体", exact: true }).first().click();
    await page.getByText("Claude · 开发").first().waitFor({ timeout: 5000 });
    await page.getByText("未接入 · 还没登录，点「接入」").first().waitFor({ timeout: 5000 });
    await page.getByText("显示其余 2 个").waitFor({ timeout: 5000 });
    const agentsText = await page.locator("main").innerText();
    for (const banned of ["missing", "0/1 成功", "agy-impl", "路由组", "分工顺序"]) {
      if (agentsText.includes(banned)) throw new Error(`[agents] should not show "${banned}" before expanding`);
    }
    // Usable agents lead; unsupported agy stays folded.
    if (agentsText.indexOf("Codex · 开发") > agentsText.indexOf("Claude · 开发")) {
      throw new Error("[agents] connected codex should be listed before unconnected claude");
    }
    await assertCleanDom("agents-light");
    await page.screenshot({ path: path.join(outDir, "agents-light.png"), fullPage: true });
    await page.getByText("显示其余 2 个").click();
    await page.getByRole("button", { name: "高级" }).click();
    await page.getByText("分工顺序").waitFor({ timeout: 5000 });
    await page.getByRole("button", { name: "切换主题" }).click();
    await page.waitForTimeout(400);
    await assertCleanDom("agents-dark");
    await page.screenshot({ path: path.join(outDir, "agents-dark.png"), fullPage: true });
    await page.getByRole("button", { name: "切换主题" }).click();

    // Check Autopilots & Event Stream message rendering
    await page.getByRole("button", { name: "运维", exact: true }).first().click();
    await page.getByText("zig build check & bun run check passed").waitFor({ timeout: 5000 });
    await assertCleanDom("autopilots-dark");

    // Mobile viewport check
    const mobileCtx = await browser.newContext({ viewport: { width: 390, height: 844 }, deviceScaleFactor: 2 });
    const mobilePage = await mobileCtx.newPage();
    mobilePage.on("pageerror", (err) => errors.push(`mobile pageerror: ${err.message}`));
    await mobilePage.goto(baseUrl, { waitUntil: "networkidle" });
    await mobilePage.getByText("3 个需求，1 个已完成").waitFor({ timeout: 10000 });
    const mobileOverflow = await mobilePage.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
    if (mobileOverflow > 2) throw new Error(`[mobile-overview] Horizontal overflow (${mobileOverflow}px)`);
    await mobilePage.screenshot({ path: path.join(outDir, "mobile-overview-light.png"), fullPage: true });
    await mobilePage.goto(`${baseUrl}/#/issues`, { waitUntil: "networkidle" });
    await mobilePage.getByText("META-T3").first().waitFor({ timeout: 10000 });
    await mobilePage.screenshot({ path: path.join(outDir, "mobile-board-dark.png") });
    await mobilePage.goto(`${baseUrl}/#/agents`, { waitUntil: "networkidle" });
    await mobilePage.getByText("Claude · 开发").first().waitFor({ timeout: 10000 });
    const agentsOverflow = await mobilePage.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
    if (agentsOverflow > 2) throw new Error(`[mobile-agents] Horizontal overflow (${agentsOverflow}px)`);
    await mobilePage.screenshot({ path: path.join(outDir, "mobile-agents.png"), fullPage: true });
    await mobileCtx.close();

    // Production at v0.19.0: every agent failed with an auth error, so none is connected. The
    // overview must say so and offer 去接入, not just "智能体都不可用".
    const unconnected = structuredClone(MOCK_TELEMETRY);
    for (const p of unconnected.gateway.profiles) {
      if (p.kind !== "agy") p.unavailable_reason = "auth: Not logged in";
    }
    unconnected.agent_connect.profiles = unconnected.agent_connect.profiles.map((c) =>
      c.kind === "agy" ? c : connectEntry(c.id, c.kind),
    );
    for (const [width, height, name] of [
      [1440, 900, "overview-unconnected"],
      [390, 844, "mobile-overview-unconnected"],
    ]) {
      const c = await browser.newContext({ viewport: { width, height }, deviceScaleFactor: 2 });
      await c.route((url) => url.pathname === "/api/v1/telemetry", (route) =>
        route.fulfill({ contentType: "application/json", body: JSON.stringify(unconnected) }),
      );
      const pg = await c.newPage();
      pg.on("pageerror", (err) => errors.push(`${name} pageerror: ${err.message}`));
      await pg.goto(baseUrl, { waitUntil: "networkidle" });
      await pg.getByText("还没有接入智能体，工厂停下了。").waitFor({ timeout: 10000 });
      await pg.getByRole("button", { name: "去接入" }).waitFor({ timeout: 5000 });
      const overflow = await pg.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
      if (overflow > 2) throw new Error(`[${name}] Horizontal overflow (${overflow}px)`);
      const shot = async (theme) =>
        pg.screenshot({ path: path.join(outDir, `${name}-${theme}.png`), fullPage: true });
      const first = await pg.evaluate(() => (document.documentElement.classList.contains("dark") ? "dark" : "light"));
      await shot(first);
      await pg.getByRole("button", { name: "切换主题" }).click();
      await pg.waitForTimeout(400);
      await shot(first === "dark" ? "light" : "dark");
      await c.close();
    }

    // Zero projects: the page shows the command that adds one, and 新需求 leads back to it.
    const empty = structuredClone(MOCK_TELEMETRY);
    Object.assign(empty.ledger, { projects: [], tickets: [], gates: [], releases: [] });
    Object.assign(empty, { intake_jobs: [], requirements: [] });
    for (const [width, height, name] of [
      [1440, 900, "overview-empty"],
      [390, 844, "mobile-overview-empty"],
    ]) {
      const c = await browser.newContext({ viewport: { width, height }, deviceScaleFactor: 2 });
      await c.route((url) => url.pathname === "/api/v1/telemetry", (route) =>
        route.fulfill({ contentType: "application/json", body: JSON.stringify(empty) }),
      );
      const pg = await c.newPage();
      pg.on("pageerror", (err) => errors.push(`${name} pageerror: ${err.message}`));
      await pg.goto(`${baseUrl}/#/agents`, { waitUntil: "networkidle" });
      await pg.keyboard.press("c");
      await pg.getByText("先添加一个项目，才能提新需求").waitFor({ timeout: 5000 });
      await pg.getByText(/project adopt owner\/repo/).waitFor({ timeout: 5000 });
      const overflow = await pg.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
      if (overflow > 2) throw new Error(`[${name}] Horizontal overflow (${overflow}px)`);
      await pg.screenshot({ path: path.join(outDir, `${name}.png`), fullPage: true });
      await c.close();
    }

    if (errors.length > 0) {
      throw new Error(`Console/page errors detected:\n${errors.join("\n")}`);
    }
    console.log(`[ui-preview] PASSED: all visual & DOM readability assertions green. Screenshots saved to ${outDir}`);
  } finally {
    await browser.close();
    server.close();
  }
}

main().catch((err) => {
  console.error("[ui-preview] FAILED:", err);
  process.exit(1);
});
