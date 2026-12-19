const API_BASE = "/api/node_admin/wallet";

const state = {
  initialized: false,
  summary: null,
  activity: null,
  lastReceipt: null,
  paymentReview: null,
  withdrawalReview: null,
  reads: new Map(),
  readsBlocked: false
};

function byId(id) {
  return typeof document === "undefined" ? null : document.getElementById(id);
}

function text(id, value) {
  const el = byId(id);
  if (el) el.textContent = value ?? "—";
}

function escapeHtml(value) {
  return String(value ?? "")
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}

function valueOfAmount(value) {
  if (value === null || value === undefined || value === "") return null;
  if (typeof value === "number" && !Number.isSafeInteger(value)) return null;
  if (typeof value === "object") {
    for (const key of ["msat", "millisatoshis", "amount_msat", "amount", "value"]) {
      if (value[key] !== undefined) return valueOfAmount(value[key]);
    }
    return null;
  }
  const digits = String(value).replace(/msat$/i, "");
  return /^\d{1,22}$/.test(digits) ? digits : null;
}

export function formatSats(value, { unknown = "Unknown" } = {}) {
  if (value === null || value === undefined || value === "") return unknown;
  const number = Number(value);
  if (!Number.isFinite(number)) return unknown;
  return `${number.toLocaleString(undefined, { maximumFractionDigits: 3 })} sats`;
}

export function formatMsatAsSats(value, options = {}) {
  const msat = valueOfAmount(value);
  return msat === null ? (options.unknown || "Unknown") : `${formatUnits(msat, 3)} sats`;
}

// The wallet API returns raw AEX-9 units as a string to preserve every digit.
export function formatDamage(raw, decimals) {
  if (decimals !== 8 || typeof raw !== "string" || !/^\d+$/.test(raw)) return null;
  return formatUnits(raw, decimals);
}

function formatUnits(raw, decimals) {
  const digits = raw.padStart(decimals + 1, "0");
  const whole = BigInt(digits.slice(0, -decimals)).toLocaleString("en-US");
  const fraction = digits.slice(-decimals).replace(/0+$/, "");
  return fraction ? `${whole}.${fraction}` : whole;
}

export function statusTone(walletState) {
  if (walletState === "ready") return "good";
  if (walletState === "degraded" || walletState === "syncing") return "warn";
  return "bad";
}

function short(value, left = 10, right = 8) {
  const string = String(value ?? "");
  if (string.length <= left + right + 3) return string || "—";
  return `${string.slice(0, left)}…${string.slice(-right)}`;
}

function timestamp(value) {
  if (value === null || value === undefined || value === "") return "—";
  const number = Number(value);
  let date;
  if (Number.isFinite(number)) {
    const millis = number > 1e12 ? number : number * 1000;
    date = new Date(millis);
  } else {
    date = new Date(value);
  }
  return Number.isNaN(date.getTime()) ? String(value) : date.toLocaleString();
}

function json(value) {
  return JSON.stringify(value, null, 2);
}

function operationKey(prefix) {
  if (globalThis.crypto?.randomUUID) return `${prefix}:${globalThis.crypto.randomUUID()}`;
  return `${prefix}:${Date.now()}:${Math.random().toString(36).slice(2)}`;
}

async function fetchJson(path, options = {}) {
  const response = await fetch(path, {
    method: options.method || "GET",
    credentials: "same-origin",
    ...(options.signal ? { signal: options.signal, cache: "no-store", redirect: "error" } : {}),
    headers: {
      accept: "application/json",
      ...(options.body ? { "content-type": "application/json" } : {}),
      ...(options.headers || {})
    },
    body: options.body ? JSON.stringify(options.body) : undefined
  });
  const raw = await response.text();
  let data;
  try {
    data = raw ? JSON.parse(raw) : {};
  } catch (_error) {
    data = { ok: false, error: "invalid_json_response", raw };
  }
  if (!response.ok) {
    const error = new Error(data.message || data.error || `Request failed (${response.status})`);
    error.status = response.status;
    error.data = data;
    throw error;
  }
  return data;
}

function setBusy(button, busy, busyText = "Working…") {
  if (!button) return;
  if (busy) {
    button.dataset.originalText = button.textContent;
    button.textContent = busyText;
    button.disabled = true;
    button.setAttribute("aria-busy", "true");
  } else {
    button.textContent = button.dataset.originalText || button.textContent;
    button.removeAttribute("aria-busy");
    button.disabled = false;
  }
}

function setNotice(message, tone = "info") {
  const notice = byId("node-wallet-notice");
  if (!notice) return;
  notice.textContent = message;
  notice.dataset.tone = tone;
}

function errorMessage(error) {
  const data = error?.data || {};
  const reason = data.reason?.message || data.reason || data.details?.reason;
  return [data.message || error?.message || "The operation failed.", reason]
    .filter(Boolean)
    .map((part) => typeof part === "string" ? part : json(part))
    .join(" ");
}

function renderFatal(error, context = "wallet") {
  setNotice(`Could not refresh ${context}: ${errorMessage(error)}`, "bad");
}

function capability(id, enabled, reason = "") {
  const badge = byId(id);
  if (!badge) return;
  badge.dataset.enabled = String(Boolean(enabled));
  badge.textContent = enabled ? "Available" : "Unavailable";
  badge.title = enabled ? "Core Lightning reports this capability is available." : (reason || "Unavailable in the current node state.");
}

function setFormEnabled(formId, enabled) {
  const form = byId(formId);
  if (!form) return;
  for (const control of form.querySelectorAll("input, textarea, select, button")) {
    control.disabled = !enabled;
  }
}

// Read errors are structured objects, not strings. Never render [object Object].
function rpcErrorCode(value, depth = 0) {
  if (!value || typeof value !== 'object' || depth > 5) return null;
  if (Number.isInteger(value.code)) return value.code;
  return rpcErrorCode(value.error, depth + 1) ?? rpcErrorCode(value.response, depth + 1);
}
function rpcErrorText(value, depth = 0) {
  if (depth > 5 || value == null) return '';
  if (typeof value === 'string') return value.slice(0, 1200);
  if (typeof value !== 'object') return '';
  return rpcErrorText(value.message, depth + 1) || rpcErrorText(value.error, depth + 1) || rpcErrorText(value.response, depth + 1);
}
export function sourceDiagnostic(name, source) {
  if (source?.ok === true) return {title: `${name} · OK`, detail: 'Observed successfully', action: '', code: null};
  const code = rpcErrorCode(source);
  const denied = code === 1502;
  const impact = name === 'feerates' ? 'Live fee estimates are unavailable. Successful balance and channel reads remain valid.' :
    name === 'listfunds' ? 'On-chain balances are unknown; funding remains blocked.' :
    name === 'listpeerchannels' ? 'Existing channels and Lightning liquidity are unknown; funding remains blocked.' : 'This read source is unavailable, not empty.';
  return {code, title: `${name} · ${denied ? 'Permission denied (1502)' : 'Read unavailable'}`,
    detail: `${rpcErrorText(source?.error) || 'The CLN read did not return a usable response.'} ${impact}`,
    action: denied ? `Create a new restricted read rune allowing ${name}; replace cln_readonly_rune and reload the CLN backend. Adding restrictions to the old rune cannot broaden it. Do not substitute the spending rune.` :
      `Test ${name} through the same CLN REST endpoint and read rune. Inspect transport errors and the returned response.`};
}
export function walletHealthNotice(summary) {
  const failed = Object.entries(summary?.sources || {}).filter(([,s]) => s?.ok !== true);
  if (!failed.length) return summary?.capabilities?.reason || 'Inspect source health for the unavailable read.';
  if (failed.length === 1 && failed[0][0] === 'feerates' &&
      ['getinfo', 'listfunds', 'listpeerchannels'].every(name => summary.sources[name]?.ok === true)) {
    const denied = rpcErrorCode(failed[0][1]) === 1502;
    return denied ? 'Fee estimates unavailable: CLN denied feerates (1502). Balance and channel reads succeeded. Update cln_readonly_rune to allow feerates, reload the CLN backend, then refresh. Inspect shows the permission details.' :
      'Fee estimates unavailable. Balance and channel reads succeeded; Inspect shows why the fee read failed.';
  }
  return failed.map(([name, source]) => sourceDiagnostic(name, source).title).join('; ') + '. Inspect source health for the impact and fix.';
}

function renderSummary(summary) {
  state.summary = summary;
  const walletState = summary.wallet_state || "unavailable";
  const stateEl = byId("node-wallet-state");
  if (stateEl) stateEl.dataset.state = walletState;
  text("node-wallet-state-label", summary.status_label || walletState);

  const observed = summary.observed_at || null;
  const observedEl = byId("node-wallet-observed-at");
  if (observedEl) {
    observedEl.textContent = observed ? timestamp(observed) : "Unknown";
    if (observed) observedEl.dateTime = observed;
    else observedEl.removeAttribute("datetime");
  }

  const node = summary.node || {};
  text("node-wallet-node-name", node.alias || short(node.id, 12, 8));
  text("node-wallet-network", node.network || "Unknown");
  text("node-wallet-blockheight", Number.isFinite(Number(node.blockheight)) ? Number(node.blockheight).toLocaleString() : "Unknown");
  text("node-wallet-channel-count", Number.isFinite(Number(node.num_active_channels)) ? `${Number(node.num_active_channels).toLocaleString()} active` : "Unknown");

  const onchain = summary.balances?.onchain || {};
  const lightning = summary.balances?.lightning || {};
  text("node-wallet-onchain-spendable", onchain.source_available ? formatSats(onchain.confirmed_spendable_sats) : "Unknown");
  const pendingParts = [onchain.reserved_sats, onchain.unconfirmed_sats, onchain.immature_sats];
  const pendingKnown = onchain.source_available && pendingParts.every(n => Number.isSafeInteger(n) && n >= 0);
  text("node-wallet-onchain-pending", pendingKnown ? formatSats(pendingParts.reduce((sum, value) => sum + value, 0)) : "Unknown");
  for (const key of ["spendable", "receivable"]) {
    const msat = lightning[`${key}_msat`];
    const amount = msat === undefined ? formatSats(lightning[`${key}_sats`]) : formatMsatAsSats(msat);
    text(`node-wallet-lightning-${key}`, lightning.source_available ? amount : "Unknown");
  }
  text("node-wallet-lightning-spendable-note", lightning.spendable_complete ? "Estimated sum across connected, normal channels" : "Partial or unavailable channel estimate");
  text("node-wallet-lightning-receivable-note", lightning.receivable_complete ? "Estimated sum across connected, normal channels" : "Partial or unavailable channel estimate");

  const caps = summary.capabilities || {};
  const reason = caps.reason || "";
  capability("node-wallet-capability-receive-lightning", caps.receive_lightning, reason);
  capability("node-wallet-capability-receive-onchain", caps.receive_onchain, reason);
  capability("node-wallet-capability-send-lightning", caps.send_lightning, reason);
  capability("node-wallet-capability-send-onchain", caps.send_onchain, reason);
  setFormEnabled("node-wallet-invoice-form", Boolean(caps.receive_lightning));
  setFormEnabled("node-wallet-address-form", Boolean(caps.receive_onchain));
  setFormEnabled("node-wallet-decode-form", Boolean(caps.send_lightning));
  setFormEnabled("node-wallet-withdraw-review-form", Boolean(caps.send_onchain));

  const warnings = summary.warnings || [];
  if (walletState === "ready") {
    setNotice("Core Lightning is ready.", "good");
  } else if (walletState === "degraded") {
    setNotice(walletHealthNotice(summary), "warn");
  } else if (walletState === "syncing") {
    const detail = warnings.map((warning) => warning.message).filter(Boolean).join(" ");
    setNotice(detail || reason || "Core Lightning is still synchronising. Sending is disabled.", "warn");
  } else {
    setNotice(reason || `Core Lightning wallet state: ${summary.status_label || walletState}.`, "bad");
  }

  renderSourceHealth();
  const summaryPre = byId("node-wallet-summary-json");
  if (summaryPre) summaryPre.textContent = json(summary);
  refreshConfirmationGates();
  const root = document.querySelector("[data-node-wallet-root]");
  if (root) root.walletSnapshot = summary;
  document.dispatchEvent(new CustomEvent("damage:walletsummary", { detail: { summary } }));
}

function sourceEntries() {
  const entries = [];
  for (const [name, source] of Object.entries(state.summary?.sources || {})) entries.push([name, source]);
  for (const [name, source] of Object.entries(state.activity?.sources || {})) entries.push([name, source]);
  return entries;
}

function renderSourceHealth() {
  const target = byId("node-wallet-source-health");
  if (!target) return;
  const entries = sourceEntries();
  if (!entries.length) {
    target.innerHTML = '<div class="node-wallet-empty">No source observations loaded.</div>';
    return;
  }
  const unique = new Map(entries);
  target.innerHTML = [...unique.entries()].map(([name, source]) => {
    const ok = source?.ok === true;
    const info = sourceDiagnostic(name, source);
    return `<article class="node-wallet-source-card" data-ok="${ok}"><strong>${escapeHtml(info.title)}</strong><span>${escapeHtml(info.detail)}</span>${info.action ? `<details><summary>Impact and remedy</summary><p>${escapeHtml(info.action)}</p></details>` : ''}</article>`;
  }).join("");
}

function renderNodeDamage(label, snapshot = null) {
  const amount = snapshot?.ok === true ? formatDamage(snapshot.balance_base_units, snapshot.decimals) : null;
  text("node-wallet-damage-value", amount ?? label);
  byId("node-wallet-damage-unit").hidden = amount === null;
  const account = snapshot?.account;
  const showAccount = typeof account === "string" && account.startsWith("ak_");
  text("node-wallet-damage-address", showAccount ? account : "");
  byId("node-wallet-damage-identity").hidden = !showAccount;
  const observed = amount !== null && snapshot?.observed_at;
  byId("node-wallet-damage-observation").hidden = !observed;
  const time = byId("node-wallet-damage-observed");
  time.dateTime = observed || "";
  time.textContent = observed ? timestamp(observed) : "";
}

// Only idempotent GETs use this path. Ordinary refreshes join the current read.
// A post-operation refresh supersedes a read started before the operation.
function walletRead(path, buttonId, force, render, fail) {
  if (state.readsBlocked) return Promise.resolve();
  const pending = state.reads.get(buttonId);
  if (pending && !force) return pending.promise;
  const button = byId(buttonId);
  if (pending) pending.controller.abort();
  else setBusy(button, true, "Refreshing…");
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 20000);
  const request = { controller };
  state.reads.set(buttonId, request);
  const current = () => state.reads.get(buttonId) === request;
  request.promise = fetchJson(`${API_BASE}/${path}`, {signal: controller.signal})
    .then(data => {
      if (current()) render(data);
    })
    .catch(error => {
      if (!current()) return;
      if (error.status === 401 || error.status === 403) {
        clearWalletReads();
        setNotice("Check your node administrator session and refresh the wallet.", "bad");
        return;
      }
      fail(controller.signal.aborted ? new Error("Read timed out. Refresh to retry.") : error);
    })
    .finally(() => {
      clearTimeout(timer);
      if (current()) {
        state.reads.delete(buttonId);
        setBusy(button, false);
      }
    });
  return request.promise;
}

function clearWalletReads() {
  for (const [id, read] of state.reads) {
    read.controller.abort();
    setBusy(byId(id), false);
  }
  state.reads.clear();
  if (byId("node-wallet-damage-value")) renderNodeDamage("Unavailable");
  renderSummary({wallet_state: "unavailable", status_label: "Unavailable"});
  renderActivity({});
  state.activity = null;
}

function loadNodeDamage() {
  if (state.readsBlocked || !byId("node-wallet-damage-value")) return;
  if (byId("node-wallet-damage-unit").hidden) renderNodeDamage("Loading…");
  return walletRead("damage", "node-wallet-damage-refresh", false,
    snapshot => renderNodeDamage("Unavailable", snapshot),
    error => renderNodeDamage("Unavailable", error.status === 503 ? error.data : null));
}

function refreshWallet({ force = false } = {}) {
  loadNodeDamage();
  loadSummary({ force });
}

function loadSummary({ force = false } = {}) {
  return walletRead("summary", "node-wallet-refresh", force, renderSummary, error => {
    // A failed refresh invalidates capabilities; old numbers must not look current.
    renderSummary({wallet_state: "unavailable", status_label: "Refresh failed", sources: {},
      balances: {}, capabilities: {}, observed_at: null});
    renderFatal(error, "node wallet");
  });
}

function makeQr(mount, value) {
  if (!mount || !value) return;
  mount.replaceChildren();
  if (typeof globalThis.QRCode !== "function") {
    mount.textContent = "QR library unavailable";
    return;
  }
  new globalThis.QRCode(mount, {
    text: value,
    width: 150,
    height: 150,
    colorDark: "#000000",
    colorLight: "#ffffff",
    correctLevel: globalThis.QRCode.CorrectLevel.M
  });
}

async function submitInvoice(event) {
  event.preventDefault();
  const button = byId("node-wallet-create-invoice");
  const amount = Number(byId("node-wallet-invoice-amount")?.value);
  const description = byId("node-wallet-invoice-description")?.value.trim() || "DamageBDD node wallet receive";
  const expiry = Number(byId("node-wallet-invoice-expiry")?.value || 3600);
  if (!Number.isSafeInteger(amount) || amount <= 0) {
    setNotice("Enter a positive whole-sat invoice amount.", "bad");
    byId("node-wallet-invoice-amount")?.focus();
    return;
  }
  setBusy(button, true, "Creating…");
  try {
    const result = await fetchJson(`${API_BASE}/invoice`, {
      method: "POST",
      body: { amount_sats: amount, description, expiry_seconds: expiry }
    });
    const bolt11 = result.result?.bolt11 || result.result?.bolt12 || "";
    const field = byId("node-wallet-invoice-bolt11");
    if (field) field.value = bolt11;
    const container = byId("node-wallet-invoice-result");
    if (container) container.hidden = false;
    makeQr(byId("node-wallet-invoice-qr"), bolt11.toUpperCase());
    const warningTarget = byId("node-wallet-invoice-warnings");
    if (warningTarget) {
      const warnings = result.warnings || [];
      warningTarget.innerHTML = warnings.length
        ? warnings.map((warning) => `<div class="node-wallet-warning"><strong>${escapeHtml(warning.code)}</strong><br>${escapeHtml(warning.message)}</div>`).join("")
        : '<div class="node-wallet-warning" style="border-left-color: var(--wallet-good)">No CLN capacity or connectivity warning was returned for this invoice.</div>';
    }
    state.lastReceipt = result;
    renderReceiptJson();
    setNotice(`Lightning invoice created for ${formatSats(amount)}.`, "good");
  } catch (error) {
    setNotice(`Invoice creation failed: ${errorMessage(error)}`, "bad");
  } finally {
    setBusy(button, false);
    refreshConfirmationGates();
  }
}

async function submitAddress(event) {
  event.preventDefault();
  const button = byId("node-wallet-generate-address");
  const addressType = byId("node-wallet-address-type")?.value || "bech32";
  setBusy(button, true, "Generating…");
  try {
    const response = await fetchJson(`${API_BASE}/address`, {
      method: "POST",
      body: { address_type: addressType }
    });
    const result = response.result || {};
    const address = result.bech32 || result.p2tr || result.address || "";
    const alternate = address === result.bech32 ? result.p2tr : result.bech32;
    const field = byId("node-wallet-address-value");
    if (field) field.value = address;
    const container = byId("node-wallet-address-result");
    if (container) container.hidden = false;
    makeQr(byId("node-wallet-address-qr"), `bitcoin:${address}`);
    text("node-wallet-address-note", addressType === "bech32"
      ? "Native SegWit bc1q address: recommended when the destination service requires CLN message signing."
      : alternate
        ? `Primary address shown. CLN also returned ${alternate}.`
        : "Fresh CLN receive address generated. Verify the full address before sharing it.");
    state.lastReceipt = response;
    renderReceiptJson();
    setNotice("Fresh Core Lightning receive address generated.", "good");
  } catch (error) {
    setNotice(`Address generation failed: ${errorMessage(error)}`, "bad");
  } finally {
    setBusy(button, false);
    refreshConfirmationGates();
  }
}

function renderReviewList(targetId, rows) {
  const target = byId(targetId);
  if (!target) return;
  target.innerHTML = rows.map(([label, value]) => `<dt>${escapeHtml(label)}</dt><dd>${escapeHtml(value ?? "—")}</dd>`).join("");
}

function invalidatePaymentReview() {
  state.paymentReview = null;
  const review = byId("node-wallet-payment-review");
  if (review) review.hidden = true;
  const confirm = byId("node-wallet-payment-confirm");
  if (confirm) confirm.checked = false;
  refreshConfirmationGates();
}

async function decodePayment(event) {
  event.preventDefault();
  const button = byId("node-wallet-decode-invoice");
  const invoice = byId("node-wallet-send-invoice")?.value.trim() || "";
  const amountField = byId("node-wallet-send-amount");
  const amount = Number(amountField?.value);
  const body = { invoice };
  if (Number.isSafeInteger(amount) && amount > 0) body.amount_sats = amount;
  setBusy(button, true, "Decoding…");
  try {
    const response = await fetchJson(`${API_BASE}/decode`, { method: "POST", body });
    const review = response.review || {};
    state.paymentReview = {
      response,
      invoice,
      amount_sats: body.amount_sats,
      idempotency_key: operationKey("node-wallet-pay")
    };
    const amountWrap = byId("node-wallet-send-amount-wrap");
    if (amountWrap) amountWrap.hidden = !review.requires_amount;
    renderReviewList("node-wallet-payment-review-list", [
      ["Type", review.type || "BOLT11"],
      ["Amount", review.payable_amount_sats == null ? "Amount required" : formatSats(review.payable_amount_sats)],
      ["Destination", review.destination || "Not supplied by invoice"],
      ["Description", review.description || "None"],
      ["Expires", review.expires_at ? timestamp(review.expires_at) : "Unknown"],
      ["Payment hash", review.payment_hash || "Missing"],
      ["Maximum fee", formatSats(Number(byId("node-wallet-maxfee")?.value || 0))]
    ]);
    const raw = byId("node-wallet-payment-decode-json");
    if (raw) raw.textContent = json(response.decoded || response);
    const panel = byId("node-wallet-payment-review");
    if (panel) panel.hidden = false;
    const confirm = byId("node-wallet-payment-confirm");
    if (confirm) confirm.checked = false;
    if (review.requires_amount && !body.amount_sats) {
      setNotice("This invoice has no amount. Enter a sat amount, then decode it again before confirming.", "warn");
      amountField?.focus();
    } else {
      setNotice("Invoice decoded. Verify every field before enabling payment.", "info");
    }
  } catch (error) {
    invalidatePaymentReview();
    const review = error?.data?.details?.review;
    if (review?.requires_amount) {
      const amountWrap = byId("node-wallet-send-amount-wrap");
      if (amountWrap) amountWrap.hidden = false;
    }
    setNotice(`Invoice review failed: ${errorMessage(error)}`, "bad");
  } finally {
    setBusy(button, false);
    refreshConfirmationGates();
  }
}

function renderReceipt(targetId, receipt, title) {
  const target = byId(targetId);
  if (!target) return;
  const receiptState = receipt.state || (receipt.ok ? "complete" : "failed");
  target.hidden = false;
  target.dataset.state = receiptState;
  const refs = [
    receipt.payment_hash ? `<p><strong>Payment hash:</strong> <code>${escapeHtml(receipt.payment_hash)}</code></p>` : "",
    receipt.txid ? `<p><strong>Transaction ID:</strong> <code>${escapeHtml(receipt.txid)}</code></p>` : "",
    receipt.operation_id ? `<p><strong>Operation:</strong> <code>${escapeHtml(receipt.operation_id)}</code></p>` : ""
  ].join("");
  target.innerHTML = `<h3>${escapeHtml(title)} · ${escapeHtml(receiptState)}</h3><p>${escapeHtml(receipt.message || "Operation response received.")}</p>${refs}<div class="node-wallet-actions"><button class="workspace-button" type="button" data-wallet-copy-value="${encodeURIComponent(json(receipt))}">Copy receipt JSON</button><button class="workspace-button" type="button" data-node-wallet-open-tab="inspect">Inspect evidence</button></div>`;
}

async function sendPayment() {
  if (!state.paymentReview) return;
  const button = byId("node-wallet-pay");
  const review = state.paymentReview.response.review || {};
  const body = {
    invoice: state.paymentReview.invoice,
    confirmed: true,
    idempotency_key: state.paymentReview.idempotency_key,
    maxfee_sats: Number(byId("node-wallet-maxfee")?.value || 10),
    retry_for_seconds: Number(byId("node-wallet-retry-for")?.value || 60),
    maxdelay_blocks: Number(byId("node-wallet-maxdelay")?.value || 144)
  };
  if (review.requires_amount) body.amount_sats = Number(byId("node-wallet-send-amount")?.value || 0);
  setBusy(button, true, "Sending once…");
  try {
    const receipt = await fetchJson(`${API_BASE}/pay`, { method: "POST", body });
    state.lastReceipt = receipt;
    renderReceipt("node-wallet-payment-receipt", receipt, "Lightning payment");
    renderReceiptJson();
    setNotice(receipt.message || "Lightning payment response received.", receipt.state === "complete" ? "good" : "warn");
    await Promise.allSettled([loadSummary({ force: true }), loadActivity({ force: true })]);
  } catch (error) {
    const receipt = error?.data || { state: "failed", message: errorMessage(error) };
    state.lastReceipt = receipt;
    renderReceipt("node-wallet-payment-receipt", receipt, "Lightning payment");
    renderReceiptJson();
    setNotice(errorMessage(error), receipt.state === "unknown" || receipt.state === "pending" ? "warn" : "bad");
  } finally {
    const confirm = byId("node-wallet-payment-confirm");
    if (confirm) confirm.checked = false;
    setBusy(button, false);
    refreshConfirmationGates();
  }
}

function currentWithdrawalDraft() {
  const sendAll = Boolean(byId("node-wallet-withdraw-all")?.checked);
  const amount = sendAll ? "all" : Number(byId("node-wallet-withdraw-amount")?.value || 0);
  return {
    destination: byId("node-wallet-withdraw-destination")?.value.trim() || "",
    amount_sats: amount,
    feerate: byId("node-wallet-withdraw-feerate")?.value || "normal",
    minconf: Number(byId("node-wallet-withdraw-minconf")?.value || 1)
  };
}

function withdrawalFingerprint(draft) {
  return json(draft);
}

function invalidateWithdrawalReview() {
  state.withdrawalReview = null;
  const review = byId("node-wallet-withdrawal-review");
  if (review) review.hidden = true;
  const confirm = byId("node-wallet-withdrawal-confirm");
  if (confirm) confirm.checked = false;
  refreshConfirmationGates();
}

function reviewWithdrawal(event) {
  event.preventDefault();
  const draft = currentWithdrawalDraft();
  if (!draft.destination || draft.destination.length < 14) {
    setNotice("Enter and verify the complete Bitcoin destination address.", "bad");
    byId("node-wallet-withdraw-destination")?.focus();
    return;
  }
  if (draft.amount_sats !== "all" && (!Number.isSafeInteger(draft.amount_sats) || draft.amount_sats <= 0)) {
    setNotice("Enter a positive whole-sat amount or choose Send all.", "bad");
    byId("node-wallet-withdraw-amount")?.focus();
    return;
  }
  state.withdrawalReview = {
    draft,
    fingerprint: withdrawalFingerprint(draft),
    idempotency_key: operationKey("node-wallet-withdraw")
  };
  renderReviewList("node-wallet-withdrawal-review-list", [
    ["Destination", draft.destination],
    ["Amount", draft.amount_sats === "all" ? "All available on-chain funds" : formatSats(draft.amount_sats)],
    ["Fee policy", draft.feerate],
    ["Minimum confirmations", String(draft.minconf)],
    ["Source wallet", "Core Lightning internal on-chain wallet"]
  ]);
  const panel = byId("node-wallet-withdrawal-review");
  if (panel) panel.hidden = false;
  const confirm = byId("node-wallet-withdrawal-confirm");
  if (confirm) confirm.checked = false;
  setNotice("Withdrawal prepared locally. Compare the full destination and amount, then confirm once.", "info");
  refreshConfirmationGates();
}

async function sendWithdrawal() {
  if (!state.withdrawalReview) return;
  const current = currentWithdrawalDraft();
  if (withdrawalFingerprint(current) !== state.withdrawalReview.fingerprint) {
    invalidateWithdrawalReview();
    setNotice("Withdrawal fields changed. Review the updated transaction again.", "warn");
    return;
  }
  const button = byId("node-wallet-withdraw");
  const body = {
    ...current,
    confirmed: true,
    idempotency_key: state.withdrawalReview.idempotency_key
  };
  setBusy(button, true, "Broadcasting once…");
  try {
    const receipt = await fetchJson(`${API_BASE}/withdraw`, { method: "POST", body });
    state.lastReceipt = receipt;
    renderReceipt("node-wallet-withdrawal-receipt", receipt, "On-chain withdrawal");
    renderReceiptJson();
    setNotice(receipt.message || "Withdrawal response received.", "good");
    await Promise.allSettled([loadSummary({ force: true }), loadActivity({ force: true })]);
  } catch (error) {
    const receipt = error?.data || { state: "failed", message: errorMessage(error) };
    state.lastReceipt = receipt;
    renderReceipt("node-wallet-withdrawal-receipt", receipt, "On-chain withdrawal");
    renderReceiptJson();
    setNotice(errorMessage(error), receipt.state === "unknown" ? "warn" : "bad");
  } finally {
    const confirm = byId("node-wallet-withdrawal-confirm");
    if (confirm) confirm.checked = false;
    setBusy(button, false);
    refreshConfirmationGates();
  }
}

function refreshConfirmationGates() {
  const caps = state.summary?.capabilities || {};
  const paymentConfirm = Boolean(byId("node-wallet-payment-confirm")?.checked);
  const review = state.paymentReview?.response?.review;
  const amountReady = review && (!review.requires_amount || Number(state.paymentReview.amount_sats) > 0);
  const payButton = byId("node-wallet-pay");
  if (payButton && payButton.getAttribute("aria-busy") !== "true") {
    payButton.disabled = !(caps.send_lightning && paymentConfirm && amountReady);
  }

  const withdrawConfirm = Boolean(byId("node-wallet-withdrawal-confirm")?.checked);
  const currentMatches = state.withdrawalReview && withdrawalFingerprint(currentWithdrawalDraft()) === state.withdrawalReview.fingerprint;
  const withdrawButton = byId("node-wallet-withdraw");
  if (withdrawButton && withdrawButton.getAttribute("aria-busy") !== "true") {
    withdrawButton.disabled = !(caps.send_onchain && withdrawConfirm && currentMatches);
  }
}

function sourcePills(sources) {
  return Object.entries(sources || {}).map(([name, source]) => {
    const ok = source?.ok === true;
    return `<span class="node-wallet-source-pill" data-ok="${ok}" title="${escapeHtml(ok ? "Observed successfully" : String(source?.error || "Unavailable"))}">${escapeHtml(name)} · ${ok ? "OK" : "Unavailable"}</span>`;
  }).join("");
}

function amountCell(msat) {
  return escapeHtml(formatMsatAsSats(msat, { unknown: "—" }));
}

function renderOnchainActivity(rows, source) {
  const target = byId("node-wallet-onchain-activity");
  if (!target) return;
  if (source?.ok !== true) {
    target.innerHTML = `<div class="node-wallet-table-error">listtransactions unavailable: ${escapeHtml(String(source?.error || "unknown error"))}</div>`;
    return;
  }
  if (!rows?.length) {
    target.innerHTML = '<div class="node-wallet-empty">CLN returned no tracked wallet transactions for this range.</div>';
    return;
  }
  target.innerHTML = `<table class="node-wallet-table"><thead><tr><th>Transaction</th><th>Block</th><th>Inputs</th><th>Outputs</th><th>Locktime</th></tr></thead><tbody>${rows.map((row) => {
    const txid = row.hash || row.txid || "";
    return `<tr><td><code title="${escapeHtml(txid)}">${escapeHtml(short(txid, 14, 10))}</code><button class="workspace-button" type="button" data-wallet-copy-value="${encodeURIComponent(txid)}">Copy</button></td><td>${escapeHtml(row.blockheight ?? "Unconfirmed")}</td><td>${escapeHtml(Array.isArray(row.inputs) ? row.inputs.length : "—")}</td><td>${escapeHtml(Array.isArray(row.outputs) ? row.outputs.length : "—")}</td><td>${escapeHtml(row.locktime ?? "—")}</td></tr>`;
  }).join("")}</tbody></table>`;
}

function renderPaymentActivity(rows, source) {
  const target = byId("node-wallet-payment-activity");
  if (!target) return;
  if (source?.ok !== true) {
    target.innerHTML = `<div class="node-wallet-table-error">listpays unavailable: ${escapeHtml(String(source?.error || "unknown error"))}</div>`;
    return;
  }
  if (!rows?.length) {
    target.innerHTML = '<div class="node-wallet-empty">No outgoing payments were returned.</div>';
    return;
  }
  target.innerHTML = `<table class="node-wallet-table"><thead><tr><th>Created</th><th>Status</th><th>Amount</th><th>Sent</th><th>Destination</th><th>Payment hash</th></tr></thead><tbody>${rows.map((row) => {
    const status = String(row.status || "unknown").toLowerCase();
    const hash = row.payment_hash || "";
    return `<tr><td>${escapeHtml(timestamp(row.created_at || row.completed_at))}</td><td><span class="node-wallet-status-text" data-state="${escapeHtml(status)}">${escapeHtml(status)}</span></td><td>${amountCell(row.amount_msat)}</td><td>${amountCell(row.amount_sent_msat)}</td><td><code>${escapeHtml(short(row.destination || row.payee || "", 12, 8))}</code></td><td><code title="${escapeHtml(hash)}">${escapeHtml(short(hash, 12, 8))}</code></td></tr>`;
  }).join("")}</tbody></table>`;
}

function renderInvoiceActivity(rows, source) {
  const target = byId("node-wallet-invoice-activity");
  if (!target) return;
  if (source?.ok !== true) {
    target.innerHTML = `<div class="node-wallet-table-error">listinvoices unavailable: ${escapeHtml(String(source?.error || "unknown error"))}</div>`;
    return;
  }
  if (!rows?.length) {
    target.innerHTML = '<div class="node-wallet-empty">No incoming invoices were returned.</div>';
    return;
  }
  target.innerHTML = `<table class="node-wallet-table"><thead><tr><th>Created</th><th>Status</th><th>Requested</th><th>Received</th><th>Label</th><th>Payment hash</th></tr></thead><tbody>${rows.map((row) => {
    const status = String(row.status || "unknown").toLowerCase();
    const hash = row.payment_hash || "";
    return `<tr><td>${escapeHtml(timestamp(row.created_at || row.paid_at || row.expires_at))}</td><td><span class="node-wallet-status-text" data-state="${escapeHtml(status)}">${escapeHtml(status)}</span></td><td>${amountCell(row.amount_msat)}</td><td>${amountCell(row.amount_received_msat)}</td><td>${escapeHtml(short(row.label || "", 18, 8))}</td><td><code title="${escapeHtml(hash)}">${escapeHtml(short(hash, 12, 8))}</code></td></tr>`;
  }).join("")}</tbody></table>`;
}

function renderActivity(activity) {
  state.activity = activity;
  const status = byId("node-wallet-activity-status");
  if (status) status.innerHTML = sourcePills(activity.sources);
  renderOnchainActivity(activity.onchain || [], activity.sources?.listtransactions);
  renderPaymentActivity(activity.outgoing_payments || [], activity.sources?.listpays);
  renderInvoiceActivity(activity.incoming_invoices || [], activity.sources?.listinvoices);
  const pre = byId("node-wallet-activity-json");
  if (pre) pre.textContent = json(activity);
  renderSourceHealth();
}

function loadActivity({ force = false } = {}) {
  const limit = Number(byId("node-wallet-activity-limit")?.value || 50);
  return walletRead(`activity?limit=${encodeURIComponent(limit)}`, "node-wallet-refresh-activity",
    force, renderActivity, error => renderFatal(error, "wallet activity"));
}

function renderReceiptJson() {
  const pre = byId("node-wallet-receipt-json");
  if (pre) pre.textContent = state.lastReceipt ? json(state.lastReceipt) : "No operation submitted.";
}

function inspectionBundle() {
  return {
    exported_at: new Date().toISOString(),
    summary: state.summary,
    activity: state.activity,
    latest_operation_receipt: state.lastReceipt
  };
}

async function copyText(value, button) {
  try {
    await navigator.clipboard.writeText(value);
    if (button) {
      const original = button.textContent;
      button.textContent = "Copied";
      setTimeout(() => { button.textContent = original; }, 1000);
    }
  } catch (_error) {
    if (button) {
      const original = button.textContent;
      button.textContent = "Copy failed";
      setTimeout(() => { button.textContent = original; }, 1200);
    }
  }
}

function selectWalletTab(name, { focus = true } = {}) {
  const tabs = [...document.querySelectorAll("[data-node-wallet-tab]")];
  if (!tabs.some((tab) => tab.dataset.nodeWalletTab === name)) return;
  const panels = [...document.querySelectorAll("[data-node-wallet-panel]")];
  for (const tab of tabs) {
    const active = tab.dataset.nodeWalletTab === name;
    tab.classList.toggle("is-active", active);
    tab.setAttribute("aria-selected", String(active));
    tab.tabIndex = active ? 0 : -1;
    if (active && focus) tab.focus();
  }
  for (const panel of panels) panel.hidden = panel.dataset.nodeWalletPanel !== name;
  if (name === "activity" && !state.activity) loadActivity();
  if (name === "inspect") {
    renderSourceHealth();
    renderReceiptJson();
  }
}

function bindTabs() {
  const tabs = [...document.querySelectorAll("[data-node-wallet-tab]")];
  tabs.forEach((tab, index) => {
    tab.addEventListener("click", () => selectWalletTab(tab.dataset.nodeWalletTab, { focus: false }));
    tab.addEventListener("keydown", (event) => {
      let next = null;
      if (event.key === "ArrowRight") next = (index + 1) % tabs.length;
      if (event.key === "ArrowLeft") next = (index - 1 + tabs.length) % tabs.length;
      if (event.key === "Home") next = 0;
      if (event.key === "End") next = tabs.length - 1;
      if (next !== null) {
        event.preventDefault();
        selectWalletTab(tabs[next].dataset.nodeWalletTab);
      }
    });
  });
}

function bindEvents() {
  byId("node-wallet-refresh")?.addEventListener("click", refreshWallet);
  byId("node-wallet-damage-refresh")?.addEventListener("click", loadNodeDamage);
  byId("node-wallet-invoice-form")?.addEventListener("submit", submitInvoice);
  byId("node-wallet-address-form")?.addEventListener("submit", submitAddress);
  byId("node-wallet-decode-form")?.addEventListener("submit", decodePayment);
  byId("node-wallet-pay")?.addEventListener("click", sendPayment);
  byId("node-wallet-withdraw-review-form")?.addEventListener("submit", reviewWithdrawal);
  byId("node-wallet-withdraw")?.addEventListener("click", sendWithdrawal);
  byId("node-wallet-payment-confirm")?.addEventListener("change", refreshConfirmationGates);
  byId("node-wallet-withdrawal-confirm")?.addEventListener("change", refreshConfirmationGates);
  byId("node-wallet-refresh-activity")?.addEventListener("click", () => loadActivity());
  byId("node-wallet-refresh-invoice-status")?.addEventListener("click", () => {
    loadActivity({ force: true });
    selectWalletTab("activity", { focus: false });
    loadSummary({ force: true });
  });
  byId("node-wallet-activity-limit")?.addEventListener("change", () => loadActivity({ force: true }));
  byId("node-wallet-copy-inspection")?.addEventListener("click", (event) => copyText(json(inspectionBundle()), event.currentTarget));

  const paymentInputs = ["node-wallet-send-invoice", "node-wallet-send-amount", "node-wallet-maxfee", "node-wallet-retry-for", "node-wallet-maxdelay"];
  for (const id of paymentInputs) byId(id)?.addEventListener("input", invalidatePaymentReview);
  const withdrawalInputs = ["node-wallet-withdraw-destination", "node-wallet-withdraw-amount", "node-wallet-withdraw-feerate", "node-wallet-withdraw-minconf"];
  for (const id of withdrawalInputs) {
    byId(id)?.addEventListener("input", invalidateWithdrawalReview);
    byId(id)?.addEventListener("change", invalidateWithdrawalReview);
  }
  byId("node-wallet-withdraw-all")?.addEventListener("change", (event) => {
    const amount = byId("node-wallet-withdraw-amount");
    if (amount) amount.disabled = event.currentTarget.checked;
    invalidateWithdrawalReview();
  });

  document.addEventListener("click", (event) => {
    const targetButton = event.target.closest("[data-node-wallet-copy-target]");
    if (targetButton) {
      const target = byId(targetButton.dataset.nodeWalletCopyTarget);
      copyText(target?.value || target?.textContent || "", targetButton);
      return;
    }
    const valueButton = event.target.closest("[data-wallet-copy-value]");
    if (valueButton) {
      copyText(decodeURIComponent(valueButton.dataset.walletCopyValue || ""), valueButton);
      return;
    }
    const openTab = event.target.closest("[data-node-wallet-open-tab]");
    if (openTab) selectWalletTab(openTab.dataset.nodeWalletOpenTab, { focus: false });
  });
}

function panelIsVisible() {
  const root = document.querySelector("[data-node-wallet-root]");
  const panel = root?.closest("[data-dashboard-view]");
  return Boolean(panel && !panel.hidden);
}

function readsBlocked(detail) {
  return (detail?.authenticated ?? window.TokenManager?.isAuthenticated?.()) === false ||
    (detail?.mode ?? window.TokenManager?.getMode?.()) === "extension";
}

export function initNodeWallet() {
  if (typeof document === "undefined" || state.initialized) return false;
  const root = document.querySelector("[data-node-wallet-root]");
  if (!root) return false;
  state.initialized = true;
  state.readsBlocked = readsBlocked();
  bindTabs();
  bindEvents();
  document.addEventListener("damage:wallet-tab", (event) => selectWalletTab(event.detail?.tab, {focus: false}));
  document.addEventListener("damage:walletrefresh", () => refreshWallet({ force: true }));
  document.addEventListener("auth:changed", (event) => {
    state.readsBlocked = readsBlocked(event.detail);
    clearWalletReads();
    if (!state.readsBlocked && panelIsVisible()) {
      refreshWallet();
      if (!byId("node-wallet-panel-activity")?.hidden) loadActivity();
    }
  });
  selectWalletTab(window.__damageWalletTab || "overview", {focus: false});
  delete window.__damageWalletTab;
  renderReceiptJson();
  document.addEventListener("damage:panelchange", (event) => {
    if (event.detail?.id === "node-wallet-admin-tab") refreshWallet();
  });
  if (panelIsVisible() || window.location.hash === "#node-wallet-admin-tab") refreshWallet();
  return true;
}

if (typeof document !== "undefined") {
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", initNodeWallet, { once: true });
  else initNodeWallet();
}
