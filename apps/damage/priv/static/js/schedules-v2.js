import * as wallet from "./wallet.js";
import { awaitScheduleOperation, isPendingOperation } from "./schedule-operations.js";
import { templateCards, templateFields, templateParams, templateDefaults, createPreviewGate } from "./schedule-templates.js";

const API = "/api/schedules/v2";
const TOKEN_DECIMALS = 8;
let mounted = false;
let host = null;
let currentRangeDays = 30;
let templateRequest = 0;
let modalReturnFocus = null;
let modalKeyHandler = null;

document.addEventListener("auth:changed", () => {
  ++templateRequest;
  host?.querySelector("#sv2-template-list")?.replaceChildren();
  hideModal();
});

export async function updateSchedulesTable() {
  ensureStyles();
  host = findHost();
  if (!host) return;
  if (!mounted || !host.querySelector(".sv2-shell")) {
    mount(host);
    mounted = true;
    await resumeMobileWalletFlow();
  }
  await Promise.all([loadSchedules(), loadAnalytics(currentRangeDays), loadStatus(), loadTemplates(), loadOperations()]);
}

function findHost() {
  const explicit = document.querySelector("[data-schedules-v2-root]");
  if (explicit) return explicit;
  return document.getElementById("schedules-tab")
    || document.querySelector("[id$='schedules-tab']")
    || document.querySelector("[data-tab='schedules']");
}

function ensureStyles() {
  if (document.querySelector('link[href^="/static/css/schedules-v2.css"]')) return;
  const link = document.createElement("link");
  link.id = "schedules-v2-css";
  link.rel = "stylesheet";
  link.href = "/static/css/schedules-v2.css?theme=semantic-v2";
  document.head.appendChild(link);
}

function mount(root) {
  root.innerHTML = `
    <div class="sv2-shell">
      <div class="sv2-heading">
        <div>
          <div class="sv2-eyebrow">Verification</div>
          <h2>Schedules</h2>
          <p>Recurring verification with dry-run budgeting and locked DAMAGE.</p>
        </div>
        <div class="sv2-heading-actions">
          <span id="sv2-chain-status" class="sv2-chain-pill" hidden></span>
          <button type="button" id="sv2-new" class="sv2-primary">+ New schedule</button>
        </div>
      </div>

      <details id="sv2-starters" class="sv2-starters" open>
        <summary>Start with a ready-made check</summary>
        <p>Choose a template, then review a 7-day budget. Nothing runs or spends until you enable it.</p>
        <div id="sv2-template-list" class="sv2-template-grid" aria-live="polite">Loading starter checks…</div>
      </details>

      <div class="sv2-toolbar">
        <div class="sv2-range" role="group" aria-label="Analytics range">
          <button type="button" data-days="1">24h</button><button type="button" data-days="7">7d</button>
          <button type="button" data-days="30" class="active">30d</button><button type="button" data-days="90">90d</button>
          <button type="button" data-days="custom">Custom</button>
        </div>
        <div id="sv2-custom-range" class="sv2-custom-range" hidden>
          <input id="sv2-range-from" type="date"><span>to</span><input id="sv2-range-to" type="date">
          <button type="button" id="sv2-range-apply">Apply</button>
        </div>
        <button type="button" id="sv2-refresh" class="sv2-secondary">Refresh</button>
      </div>

      <div id="sv2-stats" class="sv2-stats"></div>
      <div class="sv2-chart-card">
        <div class="sv2-card-title"><span>Runs & spend</span><small id="sv2-chart-caption"></small></div>
        <div id="sv2-chart" class="sv2-chart"></div>
      </div>

      <div id="sv2-operations" aria-live="polite"></div>
      <div class="sv2-list-heading">
        <div><h3>Scheduled verification</h3><span id="sv2-count"></span></div>
      </div>
      <div id="sv2-list" class="sv2-list"><div class="sv2-empty">Loading schedules…</div></div>
    </div>
    <div id="sv2-modal" class="sv2-modal" hidden></div>
    <div id="sv2-toast" class="sv2-toast" hidden></div>
  `;

  root.querySelector("#sv2-new").addEventListener("click", () => openCreateModal());
  root.querySelector("#sv2-refresh").addEventListener("click", updateSchedulesTable);
  root.querySelectorAll(".sv2-range button[data-days]").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const value = btn.dataset.days;
      root.querySelectorAll(".sv2-range button").forEach(b => b.classList.remove("active"));
      btn.classList.add("active");
      if (value === "custom") {
        root.querySelector("#sv2-custom-range").hidden = false;
        setDefaultCustomRange();
        return;
      }
      root.querySelector("#sv2-custom-range").hidden = true;
      currentRangeDays = Number(value);
      await loadAnalytics(currentRangeDays);
    });
  });
  root.querySelector("#sv2-range-apply").addEventListener("click", async () => {
    const from = dateInputEpoch(root.querySelector("#sv2-range-from").value, false);
    const to = dateInputEpoch(root.querySelector("#sv2-range-to").value, true);
    if (!from || !to || from > to) return toast("Choose a valid date range", "error");
    await loadAnalytics(null, from, to);
  });
}

async function loadStatus() {
  const pill = host.querySelector("#sv2-chain-status");
  try {
    const r = await apiFetch(`${API}/status`);
    if (r.status === "ok") {
      pill.hidden = true;
      return;
    }

    pill.hidden = false;
    pill.textContent = "Scheduling unavailable";
    pill.className = "sv2-chain-pill warn";
    pill.title = friendlyError(r.reason || "Scheduling is temporarily unavailable");
  } catch (e) {
    pill.hidden = false;
    pill.textContent = "Scheduling unavailable";
    pill.className = "sv2-chain-pill warn";
    pill.title = friendlyError(e.message || "Schedule status request failed");
  }
}

async function loadSchedules() {
  const list = host.querySelector("#sv2-list");
  try {
    const response = await apiFetch(API);
    const schedules = response.data || [];
    host.querySelector("#sv2-count").textContent = `${schedules.length} schedule${schedules.length === 1 ? "" : "s"}`;
    if (!schedules.length) {
      list.innerHTML = `<div class="sv2-empty"><strong>No scheduled verification yet.</strong><span>Create a budgeted schedule to run verification automatically.</span><button type="button" class="sv2-primary" id="sv2-empty-create">Create schedule</button></div>`;
      list.querySelector("#sv2-empty-create")?.addEventListener("click", () => openCreateModal());
      return;
    }
    list.innerHTML = schedules.map(renderSchedule).join("");
    bindScheduleActions();
  } catch (e) {
    list.innerHTML = `<div class="sv2-empty error">${escapeHtml(e.message)}</div>`;
  }
}

async function loadOperations() {
  const panel = host?.querySelector("#sv2-operations");
  if (!panel) return;
  try {
    const response = await apiFetch(`${API}/operations`);
    const operations = (Array.isArray(response.data) ? response.data : []).filter(op =>
      op.status === "running" || op.status === "reconciliation_required" ||
      op.status === "failed" || (op.status === "complete" && op.result?.status === "signing_required")
    );
    panel.innerHTML = operations.length ? `<h3>Pending operations & recovery</h3>${operations.slice(0, 20).map(op => `
      <article class="sv2-schedule">
        <strong>${escapeHtml(String(op.status).replaceAll("_", " "))}</strong>
        <p>Stage: ${escapeHtml(op.stage || "queued")} · ${escapeHtml(op.kind || "schedule")}</p>
        <p><code>${escapeHtml(op.operation_id)}</code>${op.schedule_id ? `<br>Schedule: <code>${escapeHtml(op.schedule_id)}</code>` : ""}</p>
        ${op.tx_hash ? `<p>Transaction: <code>${escapeHtml(op.tx_hash)}</code></p>` : ""}
        ${op.error ? `<p>${escapeHtml(op.error)}</p>` : ""}
        <p>${op.status === "reconciliation_required" ? "A transaction may still confirm. Do not create or fund a replacement until the chain outcome has been checked." : op.status === "running" ? "Processing on the server. Closing this page does not cancel it." : ""}</p>
        ${(op.status === "running" || op.result?.status === "signing_required") ? `<button type="button" class="sv2-secondary" data-operation="${escapeAttr(op.operation_id)}">Check / continue</button>` : ""}
      </article>`).join("")}` : "";
    panel.querySelectorAll("[data-operation]").forEach(btn => btn.addEventListener("click", async () => {
      setBusy(btn, true);
      try {
        const op = await apiFetch(`${API}/operations/${encodeURIComponent(btn.dataset.operation)}`);
        const final = await maybeSignResponse(op);
        if (final?.status === "redirect") return;
        toast(isPendingOperation(final) ? "Still pending. Use Refresh to check the same operation." : "Schedule operation completed.", isPendingOperation(final) ? "info" : "success");
        await updateSchedulesTable();
      } catch (e) { toast(e.message, "error"); await loadOperations(); }
      finally { setBusy(btn, false); }
    }));
  } catch (e) {
    panel.innerHTML = `<p class="sv2-inline-error">Cannot read pending operations: ${escapeHtml(e.message)}</p>`;
  }
}

function renderSchedule(s) {
  const status = String(s.status || "unknown");
  const remaining = Number(s.remaining ?? Math.max(0, (s.funded || 0) - (s.spent || 0) - (s.reserved || 0) - (s.refunded || 0)));
  const funded = Number(s.funded || 0);
  const spent = Number(s.spent || 0);
  const reserved = Number(s.reserved || 0);
  const pct = funded ? Math.min(100, (spent / funded) * 100) : 0;
  const last = s.last_run || null;
  const successRate = Number(s.success_rate || 0);
  return `
    <article class="sv2-schedule" data-id="${escapeAttr(s.id)}">
      <div class="sv2-schedule-top">
        <div class="sv2-feature">
          <div class="sv2-feature-title">${escapeHtml(cleanFeatureTitle(s.feature_title || "Feature"))}</div>
          <div class="sv2-feature-meta"><code title="${escapeAttr(s.feature_hash || "")}">${escapeHtml(short(s.feature_hash || ""))}</code><button type="button" class="sv2-copy" data-copy="${escapeAttr(s.feature_hash || "")}" title="Copy feature hash">⧉</button></div>
        </div>
        <span class="sv2-status ${escapeAttr(status)}">${escapeHtml(status)}</span>
      </div>
      <div class="sv2-schedule-grid">
        <div><label>Schedule</label><strong>${escapeHtml(s.cron_human || s.cron_spec || "—")}</strong><small>${escapeHtml(s.timezone || "UTC")} · ${windowLabel(s)}</small></div>
        <div><label>Next run</label><strong>${formatRelative(s.next_run_at)}</strong><small>${formatDateTime(s.next_run_at)}</small></div>
        <div><label>Last run</label><strong class="${lastStatusClass(last)}">${last ? statusSymbol(last.status) + " " + formatRelative(last.at) : "No runs yet"}</strong><small>${last ? `${formatDuration(last.duration_ms)} · ${formatDamage(last.cost)}` : "—"}</small></div>
        <div><label>Success</label><strong>${successRate.toFixed(1)}%</strong><small>${s.success_runs || 0} / ${s.total_runs || 0} runs</small></div>
      </div>
      <div class="sv2-budget">
        <div class="sv2-budget-row"><span><b>Budget</b> ${formatDamage(spent)} spent</span><span>${formatDamage(remaining)} available${reserved ? ` · ${formatDamage(reserved)} reserved` : ""}</span></div>
        <div class="sv2-progress"><i style="width:${pct.toFixed(2)}%"></i></div>
        <div class="sv2-budget-foot"><span>${formatDamage(funded)} locked</span><span>max ${formatDamage(s.max_cost_per_run || 0)} / run</span></div>
      </div>
      <div class="sv2-actions">
        <button type="button" data-action="run" class="sv2-secondary" ${status !== "active" ? "disabled" : ""}>Run now</button>
        ${status === "active" ? `<button type="button" data-action="pause" class="sv2-secondary">Pause</button>` : status === "paused" || status === "exhausted" ? `<button type="button" data-action="resume" class="sv2-secondary">Resume</button>` : ""}
        <button type="button" data-action="details" class="sv2-link">Details</button>
        <button type="button" data-action="cancel" class="sv2-danger" ${status === "cancelled" ? "disabled" : ""}>Cancel & unlock</button>
      </div>
    </article>`;
}

function bindScheduleActions() {
  host.querySelectorAll(".sv2-schedule").forEach(card => {
    const id = card.dataset.id;
    card.querySelectorAll("button[data-action]").forEach(btn => {
      btn.addEventListener("click", async () => {
        const action = btn.dataset.action;
        if (action === "details") return openDetails(id);
        if (action === "cancel" && !confirm("Cancel this schedule and unlock all unreserved DAMAGE?")) return;
        await mutateSchedule(id, action, btn);
      });
    });
  });
  host.querySelectorAll(".sv2-copy").forEach(btn => btn.addEventListener("click", () => copy(btn.dataset.copy)));
}

async function mutateSchedule(id, action, btn) {
  setBusy(btn, true);
  try {
    const path = action === "run" ? "run" : action;
    const response = await apiFetch(`${API}/${encodeURIComponent(id)}/${path}`, { method: "POST", body: "{}" });
    const final = await maybeSignResponse(response);
    if (final?.status === "redirect") return;
    if (isPendingOperation(final)) {
      toast("Operation pending. Check Pending operations before repeating this action.");
      await updateSchedulesTable(); return;
    }
    toast(action === "cancel" ? "Schedule cancelled; unlocked balance is returning to the account." : `Schedule ${action} submitted`, "success");
    await updateSchedulesTable();
  } catch (e) { toast(e.message, "error"); }
  finally { setBusy(btn, false); }
}

async function openDetails(id) {
  try {
    const [detail, history] = await Promise.all([
      apiFetch(`${API}/${encodeURIComponent(id)}`),
      apiFetch(`${API}/${encodeURIComponent(id)}/runs?limit=12`)
    ]);
    const s = detail.data || {};
    const runs = history.data || [];
    showModal(`
      <div class="sv2-modal-card sv2-details">
        <button type="button" class="sv2-modal-close" data-close aria-label="Close schedule details">×</button>
        <div class="sv2-eyebrow">Schedule</div><h3>${escapeHtml(cleanFeatureTitle(s.feature_title || "Schedule"))}</h3>
        <dl>
          <dt>Status</dt><dd>${escapeHtml(s.status || "—")}</dd>
          <dt>Schedule ID</dt><dd><code>${escapeHtml(s.id || id)}</code></dd>
          <dt>Feature hash</dt><dd><code>${escapeHtml(s.feature_hash || "—")}</code></dd>
          <dt>Cron</dt><dd><code>${escapeHtml(s.cron_spec || "—")}</code> · ${escapeHtml(s.cron_human || "")}</dd>
          <dt>Window</dt><dd>${windowLabel(s)}</dd>
          <dt>Concurrency</dt><dd>${Number(s.concurrency || 1)}</dd>
          <dt>Locked</dt><dd>${formatDamage(s.funded || 0)}</dd>
          <dt>Spent</dt><dd>${formatDamage(s.spent || 0)}</dd>
          <dt>Reserved</dt><dd>${formatDamage(s.reserved || 0)}</dd>
          <dt>Available</dt><dd>${formatDamage(s.remaining || 0)}</dd>
          <dt>Max/run</dt><dd>${formatDamage(s.max_cost_per_run || 0)}</dd>
        </dl>
        <div class="sv2-history">
          <h4>Recent runs</h4>
          ${renderRunHistory(runs)}
        </div>
      </div>`);
  } catch (e) { toast(e.message, "error"); }
}

function renderRunHistory(runs) {
  if (!runs.length) return `<div class="sv2-empty compact">No runs yet.</div>`;
  return `<div class="sv2-history-list">${runs.map(run => {
    const status = String(run.status || "unknown");
    const report = run.report_hash
      ? `<code title="${escapeAttr(run.report_hash)}">${escapeHtml(short(run.report_hash))}</code>`
      : "—";
    return `<div class="sv2-history-row">
      <span class="sv2-run-state ${escapeAttr(status)}">${statusSymbol(status)} ${escapeHtml(status.replaceAll("_", " "))}</span>
      <span>${formatDateTime(run.ended_at || run.started_at)}</span>
      <span>${formatDuration(run.duration_ms || 0)}</span>
      <span>${formatDamage(run.cost || 0)}</span>
      <span>${report}</span>
    </div>`;
  }).join("")}</div>`;
}

async function loadAnalytics(days, customFrom, customTo) {
  const now = Math.floor(Date.now() / 1000);
  const from = customFrom || now - (days || 30) * 86400;
  const to = customTo || now;
  try {
    const r = await apiFetch(`${API}/analytics?from=${from}&to=${to}`);
    const data = r.data || {};
    renderStats(data.summary || {});
    renderChart(data.buckets || []);
    host.querySelector("#sv2-chart-caption").textContent = `${formatDate(from)} – ${formatDate(to)}`;
  } catch (e) {
    host.querySelector("#sv2-chart").innerHTML = `<div class="sv2-empty error">${escapeHtml(e.message)}</div>`;
  }
}

function renderStats(s) {
  host.querySelector("#sv2-stats").innerHTML = [
    ["Active", s.active_schedules ?? 0, "scheduled jobs"],
    ["Runs", s.runs ?? 0, `${s.failed ?? 0} failed`],
    ["Success", `${Number(s.success_rate || 0).toFixed(1)}%`, `${s.success ?? 0} successful`],
    ["Spend", formatDamage(s.spend || 0), "selected range"],
    ["Budget available", formatDamage(s.budget_available || 0), "locked & unspent"]
  ].map(([k,v,n]) => `<div class="sv2-stat"><label>${k}</label><strong>${v}</strong><small>${n}</small></div>`).join("");
}

function renderChart(buckets) {
  const el = host.querySelector("#sv2-chart");
  if (!buckets.length) { el.innerHTML = `<div class="sv2-empty compact">No runs in this range.</div>`; return; }
  const maxRuns = Math.max(1, ...buckets.map(b => Number(b.runs || 0)));
  const maxSpend = Math.max(1, ...buckets.map(b => Number(b.spend || 0)));
  el.innerHTML = `<div class="sv2-bars">${buckets.map(b => {
    const rh = Math.max(4, Math.round((Number(b.runs || 0) / maxRuns) * 100));
    const sh = Math.max(2, Math.round((Number(b.spend || 0) / maxSpend) * 100));
    return `<div class="sv2-bar-col" title="${b.day}: ${b.runs} runs, ${formatDamage(b.spend)}">
      <div class="sv2-bar-stack"><i class="runs" style="height:${rh}%"></i><i class="spend" style="height:${sh}%"></i></div>
      <span>${escapeHtml(String(b.day).slice(5))}</span></div>`;
  }).join("")}</div><div class="sv2-chart-legend"><span><i class="runs"></i>Runs</span><span><i class="spend"></i>Spend</span></div>`;
}

async function loadTemplates() {
  const container = host?.querySelector("#sv2-template-list");
  if (!container) return;
  const request = ++templateRequest;
  container.textContent = "Loading starter checks…";
  try {
    const response = await apiFetch(`${API}/templates`, {cache: "no-store"});
    if (request !== templateRequest) return;
    if (!Array.isArray(response.data)) throw new Error("Invalid starter catalogue response.");
    const templateCatalog = response.data;
    container.innerHTML = templateCards(templateCatalog);
    container.querySelectorAll("[data-template-id]").forEach(button => {
      button.addEventListener("click", () => openTemplateModal(templateCatalog.find(t => t.id === button.dataset.templateId)));
    });
  } catch (error) {
    if (request !== templateRequest) return;
    container.innerHTML = `<div class="sv2-empty error">${escapeHtml(error.message)}<button type="button" class="sv2-secondary">Retry starter checks</button></div>`;
    container.querySelector("button").addEventListener("click", loadTemplates);
  }
}

function openTemplateModal(template) {
  if (!template) return;
  showModal(`
    <form id="sv2-template-form" class="sv2-modal-card sv2-create">
      <button type="button" class="sv2-modal-close" data-close aria-label="Close template dialog">×</button>
      <div class="sv2-eyebrow">Starter check · ${escapeHtml(template.category)}</div>
      <h3>${escapeHtml(template.title)}</h3><p class="sv2-form-intro">${escapeHtml(template.description)}</p>
      ${templateFields(template)}
      ${template.kind === "local_feature" ? "" : `<p class="sv2-template-note">${escapeHtml(template.authorization)}</p>
      <p class="sv2-template-note">Use public, non-secret URLs and text: these are stored in feature/report artifacts. Security probes are read-only; a pass is not a full vulnerability assessment.</p>
      <label class="sv2-consent"><input name="authorized" type="checkbox" required><span>I own this system or have explicit permission to monitor it.</span></label>`}
      <p id="sv2-template-error" class="sv2-inline-error" role="alert"></p>
      <div class="sv2-form-actions"><button type="submit" class="sv2-primary">Review schedule</button></div>
    </form>`);
  const form = document.getElementById("sv2-template-form");
  form.addEventListener("submit", async event => {
    event.preventDefault();
    if (form.dataset.busy === "true" || !form.reportValidity()) return;
    const button = form.querySelector('[type="submit"]');
    try {
      const values = Object.fromEntries(new FormData(form));
      const params = templateParams(template, values, form.elements.authorized?.checked);
      form.dataset.busy = "true";
      setBusy(button, true);
      form.querySelectorAll("input").forEach(input => { input.disabled = true; });
      form.querySelector("#sv2-template-error").textContent = "";
      const draft = await apiFetch(`${API}/templates/render`, {
        method: "POST", body: JSON.stringify({template_id: template.id, params})
      });
      if (!form.isConnected) return;
      openCreateModal(draft);
    } catch (error) {
      if (form.isConnected) form.querySelector("#sv2-template-error").textContent = error.message;
    } finally {
      if (form.isConnected) {
        delete form.dataset.busy;
        form.querySelectorAll("input").forEach(input => { input.disabled = false; });
        setBusy(button, false);
      }
    }
  });
}

function openCreateModal(draft = null) {
  const defaults = draft ? templateDefaults(draft) : null;
  const feature = defaults?.feature ?? (document.getElementById("damageTextArea")?.value || "");
  const days = defaults?.days || 30;
  const now = new Date();
  const end = new Date(Date.now() + days * 86400000);
  showModal(`
    <form id="sv2-create-form" class="sv2-modal-card sv2-create">
      <button type="button" class="sv2-modal-close" data-close aria-label="Close new schedule dialog">×</button>
      <div class="sv2-eyebrow">${defaults ? "Starter schedule" : "New schedule"}</div><h3>Schedule verification</h3>
      <p class="sv2-form-intro">Dry-run the feature, count upcoming executions, then lock a bounded DAMAGE budget before activation.</p>
      ${draft ? `<p class="sv2-template-note">${escapeHtml(draft.note)}</p>` : ""}
      <label class="sv2-field"><span>Feature</span><textarea id="sv2-feature" rows="9" required>${escapeHtml(feature)}</textarea></label>
      <div class="sv2-form-grid">
        <label class="sv2-field"><span>Frequency</span><select id="sv2-frequency">
          <option value="hourly">Every hour</option><option value="15m">Every 15 minutes</option>
          <option value="daily-utc">Daily at 09:00 UTC</option><option value="daily">Daily (local time)</option>
          <option value="weekdays">Weekdays (local time)</option><option value="custom">Custom cron</option>
        </select></label>
        <label class="sv2-field" id="sv2-time-field"><span>Time</span><input id="sv2-time" type="time" value="09:00"></label>
        <label class="sv2-field sv2-custom-cron" hidden><span>Cron (UTC)</span><input id="sv2-cron" value="${escapeAttr(defaults?.cron || "0 * * * *")}"></label>
        <label class="sv2-field"><span>Concurrency</span><input id="sv2-concurrency" type="number" min="1" max="1" value="1" disabled><small>Scheduled runs are serialized per account so measured execution cost remains exact.</small></label>
      </div>
      <div class="sv2-field"><span>Execution window</span><div class="sv2-presets">${[7,30,90].map(d => `<button type="button" data-window="${d}" class="${d === days ? "active" : ""}">${d} days</button>`).join("")}</div></div>
      <div class="sv2-form-grid">
        <label class="sv2-field"><span>Starts</span><input id="sv2-start" type="datetime-local" value="${localDateTimeValue(now)}"></label>
        <label class="sv2-field"><span>Ends</span><input id="sv2-end" type="datetime-local" value="${localDateTimeValue(end)}"></label>
      </div>
      <div class="sv2-timezone-note">Window dates use browser timezone <b>${escapeHtml(browserTimezone())}</b>. Starter daily checks use 09:00 UTC. Local daily times are converted using the start date's offset.</div>
      <div class="sv2-preview-card" id="sv2-preview-card"><div class="sv2-preview-empty">Calculate a budget before enabling this schedule. No live monitoring request is sent during preview.</div></div>
      <p id="sv2-create-error" class="sv2-inline-error" role="alert"></p>
      <div class="sv2-form-actions"><button type="button" id="sv2-preview" class="sv2-secondary">Calculate budget</button><button id="sv2-create" class="sv2-primary" disabled>Enable & lock budget</button></div>
    </form>`);
  document.getElementById("sv2-frequency").value = defaults?.frequency || "hourly";
  bindCreateForm();
}

function bindCreateForm() {
  const modal = document.getElementById("sv2-modal");
  const form = modal.querySelector("#sv2-create-form");
  const freq = form.querySelector("#sv2-frequency");
  const gate = createPreviewGate();
  let previewBusy = false, createBusy = false;
  const create = form.querySelector("#sv2-create");
  const error = form.querySelector("#sv2-create-error");
  const syncFrequency = () => {
    form.querySelector(".sv2-custom-cron").hidden = freq.value !== "custom";
    form.querySelector("#sv2-time-field").hidden = !["daily","weekdays"].includes(freq.value);
  };
  const invalidate = () => {
    gate.invalidate(); create.disabled = true;
    form.querySelector("#sv2-preview-card").innerHTML = '<div class="sv2-preview-empty">Inputs changed. Recalculate the budget before enabling.</div>';
  };
  syncFrequency();
  freq.addEventListener("change", syncFrequency);
  for (const eventName of ["input", "change"]) form.addEventListener(eventName, event => {
    if (event.target.id === "sv2-lock-display") return;
    invalidate();
  });
  form.querySelectorAll("[data-window]").forEach(btn => btn.addEventListener("click", () => {
    form.querySelectorAll("[data-window]").forEach(b => b.classList.remove("active")); btn.classList.add("active");
    const start = new Date(form.querySelector("#sv2-start").value || Date.now());
    form.querySelector("#sv2-end").value = localDateTimeValue(new Date(start.getTime() + Number(btn.dataset.window) * 86400000));
    invalidate();
  }));
  form.querySelector("#sv2-preview").addEventListener("click", async () => {
    if (previewBusy || createBusy || !form.reportValidity()) return;
    const btn = form.querySelector("#sv2-preview"); previewBusy = true; setBusy(btn, true);
    create.disabled = true; error.textContent = "";
    try {
      const spec = formSpec(form), ticket = gate.begin(spec);
      const r = await apiFetch(`${API}/preview`, {method:"POST", body: JSON.stringify(spec)});
      if (!form.isConnected) return;
      if (!gate.accept(ticket, r)) { error.textContent = "Inputs changed during preview. Recalculate the budget."; return; }
      if (!(Number(r.window?.occurrences) > 0) || !(Number(r.budget?.max_cost_per_run) > 0)) {
        gate.invalidate(); throw new Error("No billable runs in this window. Check the dates and frequency.");
      }
      renderBudgetPreview(form, r); create.disabled = false;
    } catch(e) { if (form.isConnected) error.textContent = e.message; }
    finally { previewBusy = false; if (form.isConnected) setBusy(btn,false); }
  });
  form.addEventListener("submit", async event => {
    event.preventDefault(); if (createBusy || previewBusy) return;
    try {
      const accepted = gate.current(formSpec(form));
      if (!accepted) { invalidate(); throw new Error("Calculate a fresh budget before enabling."); }
      const lock = parseDamage(form.querySelector("#sv2-lock-display").value);
      const minimum = Number(accepted.preview.budget.max_cost_per_run);
      if (!Number.isSafeInteger(lock) || lock < minimum || lock <= 0) throw new Error("Choose a valid budget covering at least one capped run.");
      createBusy = true; setBusy(create, true); error.textContent = "";
      // Do not let the user edit a feature or issue a second creation while a
      // create/sign request is pending. Closing still does not undo a submitted tx.
      form.querySelectorAll("input, textarea, select, button:not([data-close])").forEach(el => { el.disabled = true; });
      const r = await apiFetch(API, {method:"POST", body:JSON.stringify({...accepted.spec, lock_amount: lock})});
      const final = await maybeSignResponse(r, {
        keepWaiting: () => form.isConnected,
        onProgress: op => { if (form.isConnected) error.textContent = `Processing ${op.stage || "queued"}… ${op.operation_id}. Closing does not cancel a submitted transaction.`; }
      });
      if (final?.status === "redirect") return;
      if (form.isConnected) hideModal();
      if (isPendingOperation(final)) {
        toast("Creation pending. Check Pending operations; do not submit a replacement.");
        await updateSchedulesTable(); return;
      }
      toast("Schedule created and budget locked.","success"); await updateSchedulesTable();
    } catch(e) {
      if (form.isConnected) error.textContent = e.message; else toast(e.message,"error");
      await loadOperations();
    }
    finally {
      createBusy = false;
      if (form.isConnected) {
        form.querySelectorAll("input, textarea, select, button").forEach(el => { el.disabled = false; });
        form.querySelector("#sv2-concurrency").disabled = true;
        setBusy(create,false);
        try { create.disabled = !gate.current(formSpec(form)); } catch { create.disabled = true; }
      }
    }
  });
}

function formSpec(form) {
  const start = new Date(form.querySelector("#sv2-start").value);
  const end = new Date(form.querySelector("#sv2-end").value);
  if (!Number.isFinite(start.getTime()) || !Number.isFinite(end.getTime()) || end <= start) throw new Error("Choose a valid execution window.");
  return {
    feature: form.querySelector("#sv2-feature").value,
    cron_spec: buildCron(form, start),
    timezone: browserTimezone(),
    start_at: Math.floor(start.getTime()/1000),
    end_at: Math.floor(end.getTime()/1000),
    concurrency: 1,
    safety_percent: 15,
    run_safety_percent: 15
  };
}

function buildCron(form, start) {
  const freq = form.querySelector("#sv2-frequency").value;
  if (freq === "custom") return form.querySelector("#sv2-cron").value.trim();
  if (freq === "15m") return "*/15 * * * *";
  if (freq === "hourly") return "0 * * * *";
  if (freq === "daily-utc") return "0 9 * * *";
  const [h,m] = (form.querySelector("#sv2-time").value || "09:00").split(":").map(Number);
  const local = new Date(start); local.setHours(h,m,0,0);
  const minute = local.getUTCMinutes(), hour = local.getUTCHours();
  if (freq === "weekdays") return `${minute} ${hour} * * 1-5`;
  return `${minute} ${hour} * * *`;
}

function renderBudgetPreview(form, r) {
  const dry = r.dry_run || {}, w = r.window || {}, b = r.budget || {};
  const card = form.querySelector("#sv2-preview-card");
  card.innerHTML = `<div class="sv2-preview-grid">
    <div><label>Dry-run cost</label><strong>${formatDamage(dry.cost_per_run || 0)} / run</strong></div>
    <div><label>Runs in range</label><strong>${Number(w.occurrences || 0)}</strong></div>
    <div><label>Estimated</label><strong>${formatDamage(b.estimated || 0)}</strong></div>
    <div><label>Safety reserve</label><strong>${Number(b.safety_percent || 0)}%</strong></div>
  </div>
  <div class="sv2-lock-row"><div><label>Amount to lock</label><small>Recommended from dry-run + reserve</small></div><input id="sv2-lock-display" value="${formatDamageNumber(b.recommended_lock || 0)}"><input id="sv2-lock" type="hidden" data-base-units="${Number(b.recommended_lock || 0)}" data-minimum="${Number(b.max_cost_per_run || 0)}"></div>
  <div class="sv2-cap-note">Hard per-run cap: <b>${formatDamage(b.max_cost_per_run || 0)}</b>. A run above this cap is blocked from settlement.</div>`;
  const display = card.querySelector("#sv2-lock-display"), hidden = card.querySelector("#sv2-lock");
  display.addEventListener("change", () => {
    const minimum = Number(hidden.dataset.minimum || 0);
    let v = parseDamage(display.value);
    if (v < minimum) {
      v = minimum;
      toast(`Lock must cover at least one capped run (${formatDamage(minimum)}).`, "error");
    }
    hidden.dataset.baseUnits = String(v);
    display.value = formatDamageNumber(v);
  });
}

async function maybeSignResponse(response, options = {}) {
  const observe = value => awaitScheduleOperation(value,
    id => apiFetch(`${API}/operations/${encodeURIComponent(id)}`), options);
  let r = await observe(response);
  while (r && r.status === "signing_required") {
    const signed = await signPreparedTx(r.tx, {schedule_id:r.schedule_id, stage:r.stage});
    if (signed === "redirect") return {status: "redirect"};
    const submitted = await apiFetch(`${API}/tx/submit`, {method:"POST", body:JSON.stringify({schedule_id:r.schedule_id, stage:r.stage, signed_tx:signed})});
    r = await observe(submitted);
  }
  return r;
}

async function signPreparedTx(tx, state) {
  if (/Android|iPhone|iPad|iPod/i.test(navigator.userAgent)) {
    localStorage.setItem("damage_schedule_v2_pending", JSON.stringify(state));
    const callback = new URL(window.location.href); callback.searchParams.set("schedule_v2_resume","1"); callback.searchParams.set("schedule_v2_tx_hash","{transaction-hash}");
    const cancel = new URL(window.location.href); cancel.searchParams.set("schedule_v2_cancel","1");
    const params = new URLSearchParams({transaction:tx, networkId:"ae_mainnet", broadcast:"true", "x-success":callback.toString(), "x-cancel":cancel.toString()});
    window.location.href = `https://wallet.superhero.com/sign-transaction?${params.toString()}`;
    return "redirect";
  }
  const result = await wallet.signTransactionSmart(tx, window.location.href, window.location.href);
  const signed = extractSignedTx(result);
  if (!signed) throw new Error("Wallet did not return a signed transaction.");
  return signed;
}

async function resumeMobileWalletFlow() {
  const params = new URLSearchParams(window.location.search);
  const txHash = params.get("schedule_v2_tx_hash");
  if (!txHash) return;
  let pendingRaw;
  try { pendingRaw = localStorage.getItem("damage_schedule_v2_pending"); }
  catch { toast("Wallet resume requires browser storage access.", "error"); return; }
  if (!pendingRaw) return;
  try {
    const pending = JSON.parse(pendingRaw);
    localStorage.removeItem("damage_schedule_v2_pending");
    let r = await apiFetch(`${API}/tx/submit`, {method:"POST", body:JSON.stringify({...pending, tx_hash:txHash})});
    const final = await maybeSignResponse(r);
    if (final?.status === "redirect") return;
    if (isPendingOperation(final)) toast("Transaction confirmation pending. Check Pending operations.");
    else toast("Schedule transaction confirmed.","success");
  } catch(e) { toast(e.message,"error"); }
  finally {
    const url = new URL(window.location.href); url.searchParams.delete("schedule_v2_tx_hash"); url.searchParams.delete("schedule_v2_resume"); history.replaceState({},"",url);
  }
}

function extractSignedTx(result) {
  if (typeof result === "string" && result.startsWith("tx_")) return result;
  const candidates = [result?.tx, result?.signedTx, result?.signed_tx, result?.transaction, result?.result?.tx, result?.data?.tx, result?.result?.signedTx];
  return candidates.find(v => typeof v === "string" && v.length > 20) || null;
}

function showModal(html) {
  const modal = document.getElementById("sv2-modal");
  if (!modal) return;

  if (modal.hidden || !modal.contains(document.activeElement)) {
    modalReturnFocus = document.activeElement instanceof HTMLElement ? document.activeElement : null;
  }
  modal.innerHTML = `<div class="sv2-modal-backdrop">${html}</div>`;
  modal.hidden = false;

  const card = modal.querySelector(".sv2-modal-card");
  if (card) {
    card.setAttribute("role", "dialog");
    card.setAttribute("aria-modal", "true");
    card.setAttribute("tabindex", "-1");
    const title = card.querySelector("h3");
    if (title) {
      if (!title.id) title.id = `sv2-dialog-title-${Date.now()}`;
      card.setAttribute("aria-labelledby", title.id);
    }
  }

  modal.querySelectorAll("[data-close]").forEach(b => b.addEventListener("click", hideModal));
  modal.querySelector(".sv2-modal-backdrop")?.addEventListener("click", e => {
    if (e.target.classList.contains("sv2-modal-backdrop")) hideModal();
  });

  modalKeyHandler = (event) => {
    if (event.key === "Escape") {
      event.preventDefault();
      hideModal();
    }
  };
  document.addEventListener("keydown", modalKeyHandler);

  const firstFocus = modal.querySelector("[data-close], input, textarea, select, button, [href]");
  window.requestAnimationFrame(() => (firstFocus || card)?.focus?.());
}

function hideModal() {
  const modal = document.getElementById("sv2-modal");
  if (!modal || modal.hidden) return;

  if (modalKeyHandler) {
    document.removeEventListener("keydown", modalKeyHandler);
    modalKeyHandler = null;
  }

  const returnFocus = modalReturnFocus;
  modalReturnFocus = null;
  if (document.activeElement && modal.contains(document.activeElement)) {
    (returnFocus?.isConnected ? returnFocus : host?.querySelector("#sv2-new"))?.focus?.();
  }

  modal.hidden = true;
  modal.innerHTML = "";
}

async function apiFetch(url, options={}) {
  const headers = new Headers(options.headers || {}); headers.set("accept","application/json");
  if (options.method && options.method !== "GET") headers.set("content-type","application/json");
  const token = window.TokenManager?.getToken?.(); if (token) headers.set("authorization",`Bearer ${token}`);
  const signal = options.signal || (url.includes("/operations/") ? AbortSignal.timeout(30000) : undefined);
  const res = await fetch(url,{...options,headers,credentials:"include",signal});
  let body={}; try{body=await res.json();}catch(_e){}
  if(!res.ok || body.status === "notok") throw new Error(friendlyError(body.error || body.message || `Request failed (${res.status})`));
  return body;
}


function friendlyError(value) {
  const raw = String(value || "Request failed");
  const known = {
    schedule_operation_outcome_unknown: "Request outcome unknown. Check Pending operations before retrying; a transaction may still confirm.",
    schedule_operation_in_progress: "An account operation is pending or needs reconciliation. Check Pending operations.",
    pending_schedule_requires_reconciliation: "An earlier draft needs completion or reconciliation. Do not lock another budget.",
    schedule_service_busy: "Scheduling is busy. Check existing operations before retrying.",
    schedule_v2_contract_not_configured: "Scheduling has not been initialized",
    schedule_v2_contract_not_set: "Scheduling has not been initialized",
    schedule_v2_deploy_failed: "Schedule setup failed",
    schedule_v2_contract_address_store_failed: "Schedule setup could not be saved"
  };
  if (known[raw]) return known[raw];
  return raw
    .replace(/schedule_v2/gi, "schedule")
    .replace(/Schedule V2/g, "Schedule")
    .replace(/_/g, " ");
}

function setBusy(btn,busy){ if(!btn)return; if(busy){btn.dataset.label=btn.textContent;btn.disabled=true;btn.textContent="Working…";}else{btn.disabled=false;if(btn.dataset.label)btn.textContent=btn.dataset.label;} }
function toast(message,type="info"){ const el=document.getElementById("sv2-toast"); if(!el)return; el.textContent=message;el.className=`sv2-toast ${type}`;el.hidden=false;clearTimeout(el._t);el._t=setTimeout(()=>el.hidden=true,5000); }
function copy(text){ navigator.clipboard?.writeText(text||""); toast("Copied","success"); }
function short(v){ const s=String(v||""); return s.length>20?`${s.slice(0,10)}…${s.slice(-6)}`:s; }
function cleanFeatureTitle(v){ return String(v||"").replace(/^Feature:\s*/i,""); }
function formatDamage(v){ return `${formatDamageNumber(v)} DAMAGE`; }
function formatDamageNumber(v){ return (Number(v||0)/10**TOKEN_DECIMALS).toLocaleString(undefined,{maximumFractionDigits:8}); }
function parseDamage(v){ const n=Number(String(v).replace(/,/g,"")); return Number.isFinite(n)?Math.round(n*10**TOKEN_DECIMALS):0; }
function formatDuration(ms){ const n=Number(ms||0); return n<1000?`${Math.round(n)} ms`:`${(n/1000).toFixed(1)} s`; }
function formatDateTime(epoch){ if(!epoch)return "—"; return new Date(Number(epoch)*1000).toLocaleString(); }
function formatDate(epoch){ if(!epoch)return "—"; return new Date(Number(epoch)*1000).toLocaleDateString(); }
function formatRelative(epoch){ if(!epoch)return "—"; const d=Number(epoch)*1000-Date.now(), a=Math.abs(d); const future=d>0; let n,u; if(a<60000){n=Math.max(1,Math.round(a/1000));u="sec";}else if(a<3600000){n=Math.round(a/60000);u="min";}else if(a<86400000){n=Math.round(a/3600000);u="hr";}else{n=Math.round(a/86400000);u="day";}return future?`in ${n} ${u}${n===1?"":"s"}`:`${n} ${u}${n===1?"":"s"} ago`; }
function statusSymbol(s){ return String(s)==="success"?"✓":String(s).includes("fail")?"✕":"•"; }
function lastStatusClass(last){ return !last?"":String(last.status)==="success"?"good":"bad"; }
function windowLabel(s){ const start=formatDate(s.start_at), end=s.end_at?formatDate(s.end_at):"no end"; return `${start} → ${end}`; }
function browserTimezone(){ return Intl.DateTimeFormat().resolvedOptions().timeZone || "UTC"; }
function localDateTimeValue(d){ const p=n=>String(n).padStart(2,"0"); return `${d.getFullYear()}-${p(d.getMonth()+1)}-${p(d.getDate())}T${p(d.getHours())}:${p(d.getMinutes())}`; }
function setDefaultCustomRange(){ const to=new Date(), from=new Date(Date.now()-30*86400000); host.querySelector("#sv2-range-from").value=from.toISOString().slice(0,10);host.querySelector("#sv2-range-to").value=to.toISOString().slice(0,10); }
function dateInputEpoch(v,end){ if(!v)return null; const d=new Date(`${v}T${end?"23:59:59":"00:00:00"}`); return Math.floor(d.getTime()/1000); }
function escapeHtml(v){ return String(v??"").replace(/[&<>'"]/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;","'":"&#39;",'"':"&quot;"}[c])); }
function escapeAttr(v){ return escapeHtml(v); }
