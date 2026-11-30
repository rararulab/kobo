(() => {
  "use strict";

  const STAGE_ORDER = [
    "implementing",
    "verifying",
    "reviewing",
    "holdout_testing",
    "releasing",
    "researching",
    "waiting_human",
    "intake",
    "live",
    "rejected",
  ];

  const STAGE_LABELS = {
    implementing: "Implementing",
    verifying: "Verifying",
    reviewing: "Reviewing",
    holdout_testing: "Holdout Testing",
    releasing: "Releasing",
    researching: "Researching",
    waiting_human: "Waiting Human",
    intake: "Intake",
    live: "Live",
    rejected: "Rejected",
  };

  const PIPELINE_STEPS = [
    "intake",
    "implementing",
    "verifying",
    "reviewing",
    "holdout_testing",
    "releasing",
    "live",
  ];

  const state = {
    view: "pipeline",
    selectedNode: "",
    selectedProject: "",
    selectedTicketId: "",
    selectedReceiptName: "",
    search: "",
    autoRefresh: true,
    loading: true,
    error: "",
    nodes: [],
    data: null,
    timerId: null,
  };

  const $ = (id) => document.getElementById(id);

  function esc(val) {
    return String(val ?? "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  function shortSha(sha) {
    if (!sha) return "—";
    return sha.length > 10 ? sha.slice(0, 7) : sha;
  }

  function fmtTime(ts) {
    if (!ts) return "—";
    const d = new Date(ts * 1000);
    return d.toLocaleTimeString([], { hour12: false, hour: "2-digit", minute: "2-digit", second: "2-digit" });
  }

  function stageTagClass(stage) {
    if (stage === "live") return "tag-live";
    if (stage === "waiting_human" || stage === "holdout_testing") return "tag-warn";
    if (stage === "rejected") return "tag-danger";
    if (stage === "intake") return "";
    return "tag-active";
  }

  function toast(msg) {
    const el = document.createElement("div");
    el.className = "toast";
    el.textContent = msg;
    $("toast-region").appendChild(el);
    setTimeout(() => el.remove(), 3200);
  }

  async function fetchJson(url, opts) {
    const res = await fetch(url, opts);
    const text = await res.text();
    let json = null;
    try { json = JSON.parse(text); } catch { /* plain text */ }
    if (!res.ok) throw new Error((json && json.error) || `HTTP ${res.status}`);
    return json;
  }

  async function refresh() {
    try {
      const nodesRes = await fetch("/api/v1/nodes").then((r) => (r.ok ? r.json() : null)).catch(() => null);
      if (nodesRes && Array.isArray(nodesRes.nodes)) {
        state.nodes = nodesRes.nodes;
        if (!state.selectedNode && state.nodes.length > 0) state.selectedNode = state.nodes[0].name;
      }

      const qs = state.selectedNode ? `?node=${encodeURIComponent(state.selectedNode)}` : "";
      const snap = await fetchJson(`/api/v1/telemetry${qs}`);
      state.data = snap;
      state.loading = false;
      state.error = "";
      updateConnection(true);
      renderAll();
    } catch (err) {
      state.loading = false;
      state.error = err.message;
      updateConnection(false);
      renderAll();
    }
  }

  function updateConnection(ok) {
    const dot = $("conn-dot");
    const lbl = $("conn-label");
    if (!ok) {
      dot.className = "status-dot danger";
      lbl.textContent = "Disconnected";
      return;
    }
    const node = state.data?.node?.name || "local";
    const ts = state.data?.node?.timestamp;
    dot.className = "status-dot live";
    lbl.textContent = ts ? `${node} · ${fmtTime(ts)}` : `${node} · Live`;
    $("node-name").textContent = node;
  }

  function renderAll() {
    renderSidebarMeta();
    renderComposerProjects();
    renderView();
    renderInspector();
  }

  function renderSidebarMeta() {
    const ledger = state.data?.ledger;
    const tickets = ledger?.tickets || [];
    const gates = (ledger?.gates || []).filter((g) => g.status === "pending");
    const openInc = (ledger?.incidents || []).filter((i) => i.status !== "resolved");
    const usage = state.data?.usage || [];
    const receipts = state.data?.receipts || [];

    $("count-pipeline").textContent = String(tickets.length);
    $("count-gates").textContent = String(gates.length);
    $("count-usage").textContent = String(usage.length);
    $("count-incidents").textContent = String(openInc.length);
    $("count-receipts").textContent = String(receipts.length);

    const nodes = state.nodes.length > 0
      ? state.nodes
      : (state.data?.node ? [{ name: state.data.node.name, timestamp: state.data.node.timestamp }] : []);
    $("nodes-list").innerHTML = nodes.length === 0
      ? `<div class="mini-item"><span class="mini-meta">No nodes yet</span></div>`
      : nodes.map((n) => `
          <button class="mini-item ${n.name === (state.selectedNode || state.data?.node?.name) ? "selected" : ""}" data-node="${esc(n.name)}">
            <span class="mini-item-left"><span class="status-dot live"></span><span class="mini-item-name">${esc(n.name)}</span></span>
            <span class="mini-meta">${fmtTime(n.timestamp)}</span>
          </button>
        `).join("");

    const projects = ledger?.projects || [];
    $("projects-list").innerHTML = projects.length === 0
      ? `<div class="mini-item"><span class="mini-meta">No projects</span></div>`
      : projects.map((p) => `
          <button class="mini-item ${state.selectedProject === p.id ? "selected" : ""}" data-project="${esc(p.id)}">
            <span class="mini-item-left"><span class="mono-id">${esc(p.id)}</span><span class="mini-item-name">${esc(p.name)}</span></span>
            <span class="mini-meta">${shortSha(p.active_sha)}</span>
          </button>
        `).join("");

    const pill = $("active-project-pill");
    if (state.selectedProject) {
      pill.textContent = `${state.selectedProject} ✕`;
      pill.classList.remove("hidden");
    } else {
      pill.classList.add("hidden");
    }

    const up = state.data?.self_upgrade;
    const cDot = $("canary-dot");
    const cTxt = $("canary-text");
    if (up?.frozen) {
      cDot.className = "status-dot danger";
      cTxt.textContent = `Canary frozen (${up.consecutive_failures} fails)`;
    } else if (up) {
      cDot.className = "status-dot live";
      cTxt.textContent = `Canary ok · ${up.upgrades_succeeded} promoted`;
    }
  }

  function renderComposerProjects() {
    const sel = $("cmp-project");
    const projects = state.data?.ledger?.projects || [];
    const current = sel.value;
    if (projects.length === 0) {
      sel.innerHTML = `<option value="META">META</option>`;
      return;
    }
    sel.innerHTML = projects.map((p) => `<option value="${esc(p.id)}">${esc(p.id)} — ${esc(p.name)}</option>`).join("");
    if (current && projects.some((p) => p.id === current)) sel.value = current;
  }

  function filteredTickets() {
    const q = state.search.trim().toLowerCase();
    return (state.data?.ledger?.tickets || []).filter((t) => {
      if (state.selectedProject && t.project_id !== state.selectedProject) return false;
      if (!q) return true;
      return (
        t.id.toLowerCase().includes(q) ||
        t.title.toLowerCase().includes(q) ||
        t.stage.toLowerCase().includes(q) ||
        t.kind.toLowerCase().includes(q)
      );
    });
  }

  function renderView() {
    const titles = {
      pipeline: "Active Pipeline",
      gates: "Human Gates",
      gateway: "Agent Gateway",
      incidents: "Incidents & Feed",
      receipts: "Receipts & Logs",
    };
    $("view-title").textContent = titles[state.view] || "Kobo";
    document.querySelectorAll(".nav-item").forEach((el) => {
      el.classList.toggle("active", el.dataset.view === state.view);
    });

    const root = $("view-root");
    if (state.loading) {
      root.innerHTML = `<div class="skeleton-row"></div><div class="skeleton-row"></div><div class="skeleton-row"></div>`;
      return;
    }
    if (state.error && !state.data) {
      root.innerHTML = `
        <div class="empty-state">
          <h2 class="empty-title">Unable to reach Kobo telemetry</h2>
          <p class="empty-desc">${esc(state.error)}. Start <code>kobo serve</code> locally or configure <code>KOBO_TELEMETRY_URL</code> on your worker node.</p>
          <button class="btn-primary" id="btn-retry">Retry connection</button>
        </div>`;
      const retry = $("btn-retry");
      if (retry) retry.onclick = refresh;
      return;
    }

    if (state.view === "pipeline") renderPipeline(root);
    else if (state.view === "gates") renderGates(root);
    else if (state.view === "gateway") renderGateway(root);
    else if (state.view === "incidents") renderIncidents(root);
    else if (state.view === "receipts") renderReceipts(root);
  }

  function isShaPinned(t) {
    return Boolean(t.candidate_sha && t.verified_sha === t.candidate_sha && t.reviewed_sha === t.candidate_sha);
  }

  function renderPipeline(root) {
    const tickets = filteredTickets();
    if (tickets.length === 0) {
      root.innerHTML = `
        <div class="empty-state">
          <h2 class="empty-title">Pipeline clear</h2>
          <p class="empty-desc">No tickets match this filter. Press <kbd>C</kbd> to create a ticket, or label a GitHub issue <code>kobo:auto</code> to trigger autonomous execution.</p>
        </div>`;
      return;
    }

    const html = STAGE_ORDER.map((stage) => {
      const items = tickets.filter((t) => t.stage === stage);
      if (items.length === 0) return "";
      return `
        <section class="group-block">
          <div class="group-header">
            <div class="group-header-left">
              <span class="tag ${stageTagClass(stage)}">${esc(STAGE_LABELS[stage] || stage)}</span>
              <span class="group-count">${items.length}</span>
            </div>
          </div>
          ${items.map((t) => `
            <div class="ticket-row ${state.selectedTicketId === t.id ? "selected" : ""}" data-ticket="${esc(t.id)}">
              <span class="prio-badge prio-${t.priority}">P${t.priority}</span>
              <span class="mono-id">${esc(t.id)}</span>
              <span class="row-title">${esc(t.title)}</span>
              <span class="tag">${esc(t.kind)}</span>
              <span class="tag tag-mono ${isShaPinned(t) ? "tag-live" : ""}" title="Candidate SHA">${isShaPinned(t) ? "✓ " : ""}${esc(shortSha(t.candidate_sha))}</span>
              <span class="mono-id">${esc(t.project_id)}</span>
            </div>
          `).join("")}
        </section>
      `;
    }).join("");
    root.innerHTML = html;
  }

  function renderGates(root) {
    const gates = state.data?.ledger?.gates || [];
    const pending = gates.filter((g) => g.status === "pending");
    const resolved = gates.filter((g) => g.status !== "pending");

    const pendingHtml = pending.length === 0
      ? `<div class="empty-state"><h2 class="empty-title">No pending founder decisions</h2><p class="empty-desc">Autonomous agents will only pause here for billing, secret authorization, or exhausted research budgets.</p></div>`
      : pending.map((g) => `
          <div class="gate-row">
            <div class="gate-info">
              <div><span class="tag tag-warn">${esc(g.category)}</span> <span class="mono-id">${esc(g.id)} · ${esc(g.project_id)}/${esc(g.ticket_id)}</span></div>
              <div class="gate-prompt">${esc(g.prompt)}</div>
            </div>
            <div class="gate-actions">
              <button class="btn-primary" data-gate-resolve="${esc(g.id)}" data-approve="true" data-budget="500">Approve (+500c)</button>
              <button class="btn-danger" data-gate-resolve="${esc(g.id)}" data-approve="false" data-budget="0">Reject</button>
            </div>
          </div>
        `).join("");

    const resolvedHtml = resolved.length === 0 ? "" : `
      <div class="panel-section">
        <h2 class="panel-title">Resolved Gates (${resolved.length})</h2>
        <table class="data-table">
          <thead><tr><th>ID</th><th>Category</th><th>Ticket</th><th>Status</th><th>Note</th></tr></thead>
          <tbody>
            ${resolved.map((g) => `
              <tr>
                <td class="mono-id">${esc(g.id)}</td>
                <td>${esc(g.category)}</td>
                <td class="mono-id">${esc(g.ticket_id)}</td>
                <td><span class="tag ${g.status === "approved" ? "tag-live" : "tag-danger"}">${esc(g.status)}</span></td>
                <td>${esc(g.resolution_note)}</td>
              </tr>
            `).join("")}
          </tbody>
        </table>
      </div>`;

    root.innerHTML = pendingHtml + resolvedHtml;
  }

  function renderGateway(root) {
    const gw = state.data?.gateway || { groups: [], profiles: [] };
    const usage = (state.data?.usage || []).slice().reverse();
    const nowSec = Math.floor(Date.now() / 1000);

    root.innerHTML = `
      <div class="panel-section">
        <h2 class="panel-title">Failover Routing Groups</h2>
        <div class="route-grid">
          ${(gw.groups || []).map((g) => `
            <div class="route-item">
              <div class="route-name"><span>${esc(g.name)}</span><span class="tag">${esc(g.strategy)}</span></div>
              <div class="route-chain">${(g.members || []).map((m, i) => `${i > 0 ? '<span class="chain-arrow">→</span>' : ""}<span>${esc(m)}</span>`).join("")}</div>
            </div>
          `).join("")}
        </div>
      </div>

      <div class="panel-section">
        <h2 class="panel-title">Agent Profiles</h2>
        <table class="data-table">
          <thead><tr><th>Profile</th><th>Kind</th><th>Approval</th><th>Timeout</th><th>Health</th></tr></thead>
          <tbody>
            ${(gw.profiles || []).map((p) => {
              const cooling = p.cooldown_until && p.cooldown_until > nowSec;
              return `
                <tr>
                  <td class="mono-id">${esc(p.id)}</td>
                  <td>${esc(p.kind)}</td>
                  <td><span class="tag">${esc(p.approval_mode)}</span></td>
                  <td class="mono-id">${esc(p.print_timeout || "default")}</td>
                  <td><span class="tag ${!p.enabled ? "" : cooling ? "tag-warn" : "tag-live"}">${!p.enabled ? "disabled" : cooling ? "cooldown" : "healthy"}</span></td>
                </tr>`;
            }).join("")}
          </tbody>
        </table>
      </div>

      <div class="panel-section">
        <h2 class="panel-title">Recent Invocations (${usage.length})</h2>
        ${usage.length === 0 ? `<p class="empty-desc" style="margin:0">No agent invocations recorded yet.</p>` : `
          <table class="data-table">
            <thead><tr><th>Time</th><th>Group</th><th>Profile</th><th>Duration</th><th>Status</th><th>Receipt</th></tr></thead>
            <tbody>
              ${usage.map((u) => `
                <tr>
                  <td class="mono-id">${fmtTime(u.timestamp)}</td>
                  <td>${esc(u.group)}</td>
                  <td class="mono-id">${esc(u.profile_id)}</td>
                  <td class="mono-id">${u.duration_ms}ms</td>
                  <td><span class="tag ${u.passed ? "tag-live" : u.rate_limited ? "tag-warn" : "tag-danger"}">${u.passed ? "pass" : u.rate_limited ? "429" : `exit ${u.exit_code}`}</span></td>
                  <td class="mono-id">${esc((u.receipt_path || "").split("/").pop())}</td>
                </tr>
              `).join("")}
            </tbody>
          </table>
        `}
      </div>
    `;
  }

  function renderIncidents(root) {
    const incidents = (state.data?.ledger?.incidents || []).slice().reverse();
    const events = (state.data?.events || []).slice().reverse();
    const up = state.data?.self_upgrade || {};

    root.innerHTML = `
      <div class="panel-section">
        <h2 class="panel-title">Self-Upgrade Canary &amp; Incidents (${incidents.length})</h2>
        <div class="kv-grid" style="margin-bottom:12px">
          <div class="kv-key">Canary State</div><div class="kv-val">${up.frozen ? "FROZEN" : "ACTIVE"} (${up.upgrades_succeeded || 0} promoted / ${up.upgrades_rolled_back || 0} rolled back)</div>
          <div class="kv-key">Last Good SHA</div><div class="kv-val">${esc(up.last_good_sha || "—")}</div>
        </div>
        ${incidents.length === 0 ? `<p class="empty-desc" style="margin:0">No production or CI incidents logged.</p>` : `
          <table class="data-table">
            <thead><tr><th>ID</th><th>Sev</th><th>Fingerprint</th><th>Hits</th><th>Ticket</th><th>Status</th></tr></thead>
            <tbody>
              ${incidents.map((inc) => `
                <tr data-ticket="${esc(inc.linked_ticket_id || "")}" style="cursor:pointer">
                  <td class="mono-id">${esc(inc.id)}</td>
                  <td><span class="tag ${inc.severity === "p0" ? "tag-danger" : "tag-warn"}">${esc(inc.severity)}</span></td>
                  <td class="mono-id">${esc(inc.fingerprint)}</td>
                  <td class="mono-id">${inc.occurrences}</td>
                  <td class="mono-id">${esc(inc.linked_ticket_id)}</td>
                  <td><span class="tag ${inc.status === "resolved" ? "tag-live" : "tag-danger"}">${esc(inc.status)}</span></td>
                </tr>
              `).join("")}
            </tbody>
          </table>
        `}
      </div>

      <div class="panel-section">
        <h2 class="panel-title">Ledger Event Stream (${events.length})</h2>
        <table class="data-table">
          <thead><tr><th>Seq</th><th>Time</th><th>Kind</th><th>Actor</th><th>Entity</th><th>Detail</th></tr></thead>
          <tbody>
            ${events.map((ev) => `
              <tr>
                <td class="mono-id">#${ev.seq}</td>
                <td class="mono-id">${fmtTime(ev.timestamp)}</td>
                <td class="mono-id">${esc(ev.kind)}</td>
                <td>${esc(ev.actor)}</td>
                <td class="mono-id">${esc(ev.entity_id)}</td>
                <td>${esc(ev.payload)}</td>
              </tr>
            `).join("")}
          </tbody>
        </table>
      </div>
    `;
  }

  function renderReceipts(root) {
    const q = state.search.trim().toLowerCase();
    const receipts = (state.data?.receipts || []).filter((r) => !q || r.name.toLowerCase().includes(q));
    if (receipts.length === 0) {
      root.innerHTML = `<div class="empty-state"><h2 class="empty-title">No receipts yet</h2><p class="empty-desc">Execution receipts from sandbox runs, verifiers, and agent dispatches appear here automatically.</p></div>`;
      return;
    }
    if (!state.selectedReceiptName || !receipts.some((r) => r.name === state.selectedReceiptName)) {
      state.selectedReceiptName = receipts[0].name;
    }
    const active = receipts.find((r) => r.name === state.selectedReceiptName) || receipts[0];

    root.innerHTML = `
      <div class="receipts-split">
        <div class="receipts-list">
          ${receipts.map((r) => `
            <button class="receipt-item ${r.name === active.name ? "selected" : ""}" data-receipt="${esc(r.name)}">
              <span class="mono-id" style="color:var(--ink-primary);overflow:hidden;text-overflow:ellipsis">${esc(r.name)}</span>
              <span class="mini-meta">${r.size_bytes}B</span>
            </button>
          `).join("")}
        </div>
        <div class="receipt-viewer">
          <div class="receipt-viewer-head">
            <span class="mono-id">${esc(active.name)} (${active.size_bytes} bytes)</span>
            <button class="btn-ghost" id="btn-copy-log">Copy log</button>
          </div>
          <pre class="log-pre">${esc(active.tail || "(empty receipt)")}</pre>
        </div>
      </div>
    `;
    const cp = $("btn-copy-log");
    if (cp) cp.onclick = () => navigator.clipboard?.writeText(active.tail || "").then(() => toast("Copied receipt log"));
  }

  function renderInspector() {
    const drawer = $("inspector");
    const tickets = state.data?.ledger?.tickets || [];
    const t = tickets.find((x) => x.id === state.selectedTicketId);
    if (!t) {
      drawer.classList.add("hidden");
      return;
    }
    drawer.classList.remove("hidden");
    $("insp-id").textContent = t.id;
    const st = $("insp-stage");
    st.textContent = STAGE_LABELS[t.stage] || t.stage;
    st.className = `stage-badge ${stageTagClass(t.stage)}`;

    const curIdx = PIPELINE_STEPS.indexOf(t.stage);
    const stepper = PIPELINE_STEPS.map((s, idx) => {
      const cls = s === t.stage ? "current" : (curIdx > idx ? "done" : "");
      return `<span class="step-chip ${cls}">${esc(STAGE_LABELS[s] || s)}</span>`;
    }).join("");

    const matchingReceipts = (state.data?.receipts || []).filter((r) => r.name.includes(t.id));
    const latestRec = matchingReceipts[0];

    $("insp-body").innerHTML = `
      <h2 class="insp-title">${esc(t.title)}</h2>
      <div class="stepper">${stepper}</div>
      <div class="kv-grid">
        <div class="kv-key">Project</div><div class="kv-val">${esc(t.project_id)}</div>
        <div class="kv-key">Kind / Priority</div><div class="kv-val">${esc(t.kind)} · P${t.priority}</div>
        <div class="kv-key">Retries</div><div class="kv-val">verify ${t.verify_retries} · research ${t.research_rounds}</div>
        <div class="kv-key">Budget</div><div class="kv-val">${t.spent_cents} / ${t.budget_cents}c</div>
        <div class="kv-key">Candidate SHA</div><div class="kv-val">${esc(t.candidate_sha || "—")}</div>
        <div class="kv-key">Verified SHA</div><div class="kv-val">${esc(t.verified_sha || "—")}</div>
        <div class="kv-key">Reviewed SHA</div><div class="kv-val">${esc(t.reviewed_sha || "—")}</div>
        <div class="kv-key">Holdout SHA</div><div class="kv-val">${esc(t.holdout_sha || "—")}</div>
      </div>
      <div>
        <div class="section-heading" style="padding:0 0 6px">Brief</div>
        <p class="insp-brief">${esc(t.brief || "No brief provided.")}</p>
      </div>
      ${latestRec ? `
        <div>
          <div class="section-heading" style="padding:0 0 6px">Latest Receipt (${esc(latestRec.name)})</div>
          <pre class="log-pre" style="max-height:240px;border:1px solid var(--border-subtle);border-radius:6px">${esc(latestRec.tail)}</pre>
        </div>
      ` : ""}
    `;
  }

  async function submitComposer() {
    const mode = $("cmp-mode").value;
    const project_id = $("cmp-project").value;
    const title = $("cmp-title").value.trim();
    const msg = $("cmp-msg");
    if (!title) return;

    $("cmp-submit").disabled = true;
    msg.classList.remove("hidden");
    msg.textContent = mode === "intake" ? "Dispatching planner agent…" : "Creating ticket…";

    try {
      if (mode === "intake") {
        await fetchJson("/api/v1/intake", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ project_id, requirement: title }),
        });
        toast("Requirement decomposed into tickets");
      } else {
        await fetchJson("/api/v1/tickets", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            project_id,
            title,
            brief: title,
            kind: $("cmp-kind").value,
            priority: Number($("cmp-priority").value),
          }),
        });
        toast("Ticket created");
      }
      $("cmp-title").value = "";
      $("composer").classList.add("hidden");
      msg.classList.add("hidden");
      await refresh();
    } catch (err) {
      msg.textContent = `Error: ${err.message}`;
    } finally {
      $("cmp-submit").disabled = false;
    }
  }

  async function resolveGate(gateId, approve, extraBudget) {
    try {
      await fetchJson("/api/v1/gates/resolve", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          gate_id: gateId,
          approve,
          note: approve ? "Approved in Kobo UI" : "Rejected in Kobo UI",
          extra_budget_cents: extraBudget,
        }),
      });
      toast(`Gate ${gateId} ${approve ? "approved" : "rejected"}`);
      await refresh();
    } catch (err) {
      toast(`Gate action failed: ${err.message}`);
    }
  }

  function openCmdPalette() {
    const dlg = $("cmd-dialog");
    $("cmd-input").value = "";
    renderCmdList("");
    dlg.showModal();
    $("cmd-input").focus();
  }

  function renderCmdList(query) {
    const q = query.trim().toLowerCase();
    const actions = [
      { label: "View: Active Pipeline", hint: "1", run: () => setView("pipeline") },
      { label: "View: Human Gates", hint: "2", run: () => setView("gates") },
      { label: "View: Agent Gateway", hint: "3", run: () => setView("gateway") },
      { label: "View: Incidents & Feed", hint: "4", run: () => setView("incidents") },
      { label: "View: Receipts & Logs", hint: "5", run: () => setView("receipts") },
      { label: "Action: New ticket / Ask Kobo", hint: "C", run: () => toggleComposer(true) },
      { label: "Action: Refresh telemetry now", hint: "R", run: () => refresh() },
      { label: "Action: Toggle dark / light theme", hint: "T", run: () => toggleTheme() },
      ...(state.data?.ledger?.tickets || []).map((t) => ({
        label: `Ticket ${t.id}: ${t.title}`,
        hint: t.stage,
        run: () => { setView("pipeline"); state.selectedTicketId = t.id; renderAll(); },
      })),
    ].filter((a) => !q || a.label.toLowerCase().includes(q));

    const list = $("cmd-list");
    list.innerHTML = actions.slice(0, 14).map((a, idx) => `
      <button class="cmd-row ${idx === 0 ? "active" : ""}" data-cmd-idx="${idx}">
        <span>${esc(a.label)}</span>
        <span class="mini-meta">${esc(a.hint)}</span>
      </button>
    `).join("");

    list.querySelectorAll(".cmd-row").forEach((btn, idx) => {
      btn.onclick = () => {
        $("cmd-dialog").close();
        actions[idx].run();
      };
    });
  }

  function setView(v) {
    state.view = v;
    $("sidebar").classList.remove("open");
    renderView();
  }

  function toggleComposer(forceOpen) {
    const el = $("composer");
    const open = forceOpen !== undefined ? forceOpen : el.classList.contains("hidden");
    el.classList.toggle("hidden", !open);
    if (open) $("cmp-title").focus();
  }

  function toggleTheme() {
    const html = document.documentElement;
    const next = html.dataset.theme === "dark" ? "light" : "dark";
    html.dataset.theme = next;
    try { localStorage.setItem("kobo-theme", next); } catch { /* ignore */ }
  }

  function resetTimer() {
    if (state.timerId) clearInterval(state.timerId);
    $("btn-autorefresh").classList.toggle("active", state.autoRefresh);
    if (state.autoRefresh) state.timerId = setInterval(refresh, 5000);
  }

  function bindEvents() {
    document.querySelectorAll(".nav-item").forEach((b) => {
      b.onclick = () => setView(b.dataset.view);
    });

    $("btn-new-ticket").onclick = () => toggleComposer();
    $("cmp-cancel").onclick = () => toggleComposer(false);
    $("cmp-submit").onclick = submitComposer;
    $("cmp-title").onkeydown = (e) => { if (e.key === "Enter") submitComposer(); };

    $("btn-cmd").onclick = openCmdPalette;
    $("cmd-input").oninput = (e) => renderCmdList(e.target.value);
    $("btn-refresh").onclick = refresh;
    $("btn-theme").onclick = toggleTheme;
    $("btn-autorefresh").onclick = () => { state.autoRefresh = !state.autoRefresh; resetTimer(); };
    $("insp-close").onclick = () => { state.selectedTicketId = ""; renderInspector(); renderView(); };
    $("btn-menu").onclick = () => $("sidebar").classList.toggle("open");
    $("active-project-pill").onclick = () => { state.selectedProject = ""; renderAll(); };
    $("search-input").oninput = (e) => { state.search = e.target.value; renderView(); };

    document.body.addEventListener("click", (e) => {
      const tRow = e.target.closest("[data-ticket]");
      if (tRow && tRow.dataset.ticket) {
        state.selectedTicketId = tRow.dataset.ticket;
        renderInspector();
        renderView();
        return;
      }
      const pBtn = e.target.closest("[data-project]");
      if (pBtn) {
        state.selectedProject = state.selectedProject === pBtn.dataset.project ? "" : pBtn.dataset.project;
        renderAll();
        return;
      }
      const nBtn = e.target.closest("[data-node]");
      if (nBtn) {
        state.selectedNode = nBtn.dataset.node;
        refresh();
        return;
      }
      const rBtn = e.target.closest("[data-receipt]");
      if (rBtn) {
        state.selectedReceiptName = rBtn.dataset.receipt;
        renderView();
        return;
      }
      const gBtn = e.target.closest("[data-gate-resolve]");
      if (gBtn) {
        resolveGate(gBtn.dataset.gateResolve, gBtn.dataset.approve === "true", Number(gBtn.dataset.budget || 0));
      }
    });

    window.addEventListener("keydown", (e) => {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "k") {
        e.preventDefault();
        openCmdPalette();
        return;
      }
      const tag = document.activeElement?.tagName;
      if (tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT") {
        if (e.key === "Escape") document.activeElement.blur();
        return;
      }
      if (e.key === "1") setView("pipeline");
      else if (e.key === "2") setView("gates");
      else if (e.key === "3") setView("gateway");
      else if (e.key === "4") setView("incidents");
      else if (e.key === "5") setView("receipts");
      else if (e.key.toLowerCase() === "c") { e.preventDefault(); toggleComposer(true); }
      else if (e.key.toLowerCase() === "r") refresh();
      else if (e.key.toLowerCase() === "t") toggleTheme();
      else if (e.key === "/") { e.preventDefault(); $("search-input").focus(); }
      else if (e.key === "Escape") { state.selectedTicketId = ""; renderInspector(); renderView(); }
    });
  }

  try {
    const saved = localStorage.getItem("kobo-theme");
    if (saved === "light" || saved === "dark") document.documentElement.dataset.theme = saved;
  } catch { /* ignore */ }

  bindEvents();
  resetTimer();
  refresh();
})();
