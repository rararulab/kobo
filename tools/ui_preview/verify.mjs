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

const MOCK_TELEMETRY = {
  node: { name: "local-rara", timestamp: nowSec, state_dir: ".factory" },
  ledger: {
    version: 1,
    projects: [
      {
        id: "META",
        name: "Kobo Factory",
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
    profiles: [
      {
        id: "agy-primary",
        kind: "agy",
        bin: "/Users/rara/.local/bin/agy",
        model: "auto",
        approval_mode: "auto",
        print_timeout: "10m",
        cooldown_secs: 300,
        cooldown_until: 0,
        enabled: true,
      },
      {
        id: "codex-review",
        kind: "codex",
        bin: "codex",
        model: "gpt-5.4",
        approval_mode: "auto",
        print_timeout: "10m",
        cooldown_secs: 300,
        cooldown_until: 0,
        enabled: true,
      },
    ],
    groups: [
      { name: "implement", strategy: "failover", cursor: 0, members: ["agy-primary", "codex-review"] },
      { name: "review", strategy: "round_robin", cursor: 1, members: ["codex-review", "agy-primary"] },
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
      timestamp: nowSec - 120,
      run_id: "impl-META-T3-41",
      group: "implement",
      profile_id: "agy-primary",
      agent_kind: "agy",
      model: "auto",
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
      profile_id: "codex-review",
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
    await page.getByText("2 个需求，1 个已完成").waitFor({ timeout: 5000 });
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
    await page.getByText("agy-primary").first().waitFor({ timeout: 5000 });
    await assertCleanDom("agents-dark");
    await page.screenshot({ path: path.join(outDir, "agents-dark.png") });

    // Check Autopilots & Event Stream message rendering
    await page.getByRole("button", { name: "运维", exact: true }).first().click();
    await page.getByText("zig build check & bun run check passed").waitFor({ timeout: 5000 });
    await assertCleanDom("autopilots-dark");

    // Mobile viewport check
    const mobileCtx = await browser.newContext({ viewport: { width: 390, height: 844 }, deviceScaleFactor: 2 });
    const mobilePage = await mobileCtx.newPage();
    mobilePage.on("pageerror", (err) => errors.push(`mobile pageerror: ${err.message}`));
    await mobilePage.goto(baseUrl, { waitUntil: "networkidle" });
    await mobilePage.getByText("2 个需求，1 个已完成").waitFor({ timeout: 10000 });
    const mobileOverflow = await mobilePage.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
    if (mobileOverflow > 2) throw new Error(`[mobile-overview] Horizontal overflow (${mobileOverflow}px)`);
    await mobilePage.screenshot({ path: path.join(outDir, "mobile-overview-light.png"), fullPage: true });
    await mobilePage.goto(`${baseUrl}/#/issues`, { waitUntil: "networkidle" });
    await mobilePage.getByText("META-T3").first().waitFor({ timeout: 10000 });
    await mobilePage.screenshot({ path: path.join(outDir, "mobile-board-dark.png") });
    await mobileCtx.close();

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
