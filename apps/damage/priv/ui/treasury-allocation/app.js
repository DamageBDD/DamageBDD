import { TERMINAL, PENDING_CREDIT, DISCARDABLE, uint, btcText, satsText,
  percentText, geometry, draft, workerView, balanceFresh, newRequestId } from './model.js';
if (document.documentElement.dataset.treasuryBoot === 'failed') throw new Error('treasury_start_cancelled');
const $ = id => document.getElementById(id);
const API = '/api/admin/mm/allocation';
const state = { busy: false, statusOkay: false, topup: { state: 'idle' }, preview: null,
  balance: null, balanceAt: 0, balanceKey: '', balanceRequest: 0, balanceBusy: false,
  status: null, readingStatus: false, draft: null, draftError: '', previewKey: '', requestIdError: null };
let requestId = null;
const newId = () => newRequestId();
function rememberId() {
  if (requestId) { try { sessionStorage.setItem('damage-treasury-allocation-id', requestId); } catch {} }
}
function initializeRequestId() {
  // Storage can be unavailable independently of the RNG. A broken RNG must
  // not stop read-only monitoring or silently enable an untracked mutation.
  let saved = null;
  try { saved = sessionStorage.getItem('damage-treasury-allocation-id'); } catch {}
  try {
    const candidate = newId();
    if (saved != null && !/^[A-Za-z0-9_-]{8,128}$/.test(saved)) {
      throw new Error('stored_request_id_invalid');
    }
    requestId = saved || candidate; rememberId();
  } catch (e) { state.requestIdError = e.message; }
}
initializeRequestId();
function text(id, value) { $(id).textContent = String(value ?? '—'); }
function notice(message, tone = 'info') { text('notice', message); $('notice').dataset.tone = tone; }
function label(v) { return String(v ?? 'unknown').replaceAll('_', ' '); }
function safeSats(v) { try { return satsText(v); } catch { return 'Unavailable'; } }
function explain(error) {
  const map = {
    insufficient_allocation_capacity: 'The amount cannot fit after keeping the reserve in untouched outputs and allowing for fees. A single output cannot be both spent and retained.',
    allocation_below_one_satoshi: 'This percentage rounds to zero sats. Nothing was prepared or sent.',
    unresolved_node_topup: 'A prior top-up is unresolved. Recover that operation; do not create another transfer.',
    wallet_fee_cap_exceeded: 'The prepared transaction exceeds your fee cap. It was not sent. Review and discard this preparation before trying again.',
    node_admin_required: 'node_admin_required: sign in with a node-admin session. This is not a missing Coinstore API key; use My exchange for your account connection.',
    secure_random_unavailable: 'Secure randomness is unavailable. Monitoring remains available; allocation actions are disabled. Use a supported browser over HTTPS.',
    stored_request_id_invalid: 'The saved allocation request ID is invalid. Allocation actions are disabled; inspect the existing operation before changing browser storage.',
    node_balance_timeout: 'Wallet read timed out. Previously observed balances are not current.',
    node_balance_read_failed: 'Wallet balance could not be read. Check CLN connectivity; no funds are moved.'
  };
  const key = typeof error === 'string' ? error : JSON.stringify(error);
  return map[key] || key || 'Request failed';
}
function pair(list, name, value) {
  const dt = document.createElement('dt'), dd = document.createElement('dd');
  dt.textContent = name; dd.textContent = String(value ?? '—'); list.append(dt, dd);
}
function formRequest() {
  return { unit: $('unit').value, amount: $('amount').value.trim(), request_id: requestId,
    reserve_sats: $('reserve-sats').value.trim(), max_fee_sats: $('fee-sats').value.trim(),
    max_fee_bps: $('fee-bps').value.trim(), minconf: $('minconf').value.trim(), feerate: $('feerate').value };
}
function balanceLimits() {
  const r = formRequest(); return { reserve_sats: r.reserve_sats, max_fee_sats: r.max_fee_sats, minconf: r.minconf };
}
function key(o) { return JSON.stringify(o); }
function freshBalance() {
  return state.balanceKey === key(balanceLimits()) && balanceFresh(state.balance, performance.now() - state.balanceAt);
}
function pill(id, message, tone) { text(id, message); $(id).dataset.tone = tone; }
function controls() {
  const active = !TERMINAL.has(state.topup.state), blocked = state.busy || !state.statusOkay || Boolean(state.requestIdError);
  const expiry = state.topup.expires_ms;
  const approvedReady = state.topup.state === 'prepared' && Number.isFinite(expiry) && expiry > Date.now();
  $('allocation-fields').disabled = blocked || active;
  $('allocation-range').disabled = blocked || active || !freshBalance() || uint(state.balance?.capacity?.percentage_base_sats || '0') === 0n;
  document.querySelectorAll('[data-percent]').forEach(b => { b.disabled = $('allocation-range').disabled; });
  $('preview').disabled = blocked || active || state.balanceBusy || !freshBalance() || !state.draft;
  $('prepare').disabled = blocked || active || !freshBalance() || !state.preview || state.previewKey !== key(formRequest());
  $('approval-area').hidden = state.topup.state !== 'prepared';
  $('approved').disabled = blocked || !approvedReady;
  $('confirm').disabled = blocked || !approvedReady || !$('approved').checked;
  $('discard').disabled = blocked || !DISCARDABLE.has(state.topup.state);
  $('check-credit').disabled = blocked || !PENDING_CREDIT.has(state.topup.state);
  $('new-allocation').disabled = blocked || active;
  $('refresh-status').disabled = state.busy || state.readingStatus;
  if (state.topup.state === 'prepared') text('approval-expiry', approvedReady ? `Approval expires ${new Date(expiry).toLocaleTimeString()}.` : 'Approval expired. Discard this preparation; sending is disabled.');
}
function renderDraft() {
  state.draft = null; state.draftError = '';
  const cap = state.balance?.capacity;
  let drawn = null;
  if (freshBalance() && $('amount').value.trim()) {
    try { state.draft = draft(formRequest(), cap); drawn = state.draft; }
    catch (e) { state.draftError = e.message; }
  }
  // A prepared transaction keeps its original sizing snapshot; newly reserved
  // UTXOs must not make the approved plan appear to disappear from this ring.
  if (!TERMINAL.has(state.topup.state) && state.topup.allocation?.input_capacity_sats != null) {
    const a = state.topup.allocation;
    const input = uint(a.input_capacity_sats), amount = uint(state.topup.amount_sats);
    const fee = uint(state.topup.fee_sats ?? state.topup.max_fee_sats);
    drawn = { input, base: uint(a.percentage_base_sats), amount, fee, remaining: input > amount + fee ? input - amount - fee : 0n };
  }
  $('amount-warning').hidden = !state.draftError; text('amount-warning', state.draftError);
  text('allocatable-sats', safeSats(drawn?.base ?? cap?.percentage_base_sats));
  text('draft-transfer', drawn ? safeSats(drawn.amount) : '—');
  text('draft-fee', drawn ? safeSats(drawn.fee) : '—');
  text('draft-fee-label', !TERMINAL.has(state.topup.state) && state.topup.fee_sats != null ? 'Verified fee' : 'Fee ceiling');
  text('draft-remaining', drawn ? safeSats(drawn.remaining) : '—');
  const transfer = drawn ? geometry(drawn.amount, drawn.input) : 0;
  const fee = drawn ? Math.min(100 - transfer, geometry(drawn.fee, drawn.input)) : 0;
  $('ring-transfer').setAttribute('stroke-dasharray', `${transfer} ${100 - transfer}`);
  $('ring-fee').setAttribute('stroke-dasharray', `${fee} ${100 - fee}`);
  $('ring-fee').setAttribute('stroke-dashoffset', String(-transfer));
  text('ring-percent', drawn ? percentText(drawn.amount, drawn.input) : '0%');
  if (state.draft) {
    const d = state.draft;
    text('amount-conversion', `${safeSats(d.amount)} · ${btcText(d.amount)} BTC · ${percentText(d.amount, d.base)} of allocatable BTC`);
    const raw = d.base === 0n ? 0n : d.amount * 1000n / d.base;
    $('allocation-range').value = String(raw > 1000n ? 1000n : raw);
    text('range-value', percentText(d.amount, d.base));
    $('allocation-range').setAttribute('aria-valuetext', `${percentText(d.amount, d.base)} of allocatable BTC`);
  } else {
    text('amount-conversion', freshBalance() ? 'Enter an exact amount or choose a percentage below.' : 'A fresh wallet balance is required before preparing an allocation.');
    $('allocation-range').value = '0'; text('range-value', '0%');
  }
  document.querySelectorAll('[data-percent]').forEach(b => {
    b.setAttribute('aria-pressed', String($('unit').value === 'percent' && $('amount').value.trim() === b.dataset.percent));
  });
  controls();
}
function renderBalance(b) {
  const o = b.onchain, ln = b.lightning;
  const fresh = freshBalance();
  pill('balance-health', fresh ? '● Fresh observation' : b.state === 'ready' ? 'Stale / limits changed' : label(b.state || 'unavailable'), fresh ? 'good' : 'warning');
  text('node-btc', o ? btcText(o.total_sats) : '—');
  text('node-sats', o ? safeSats(o.total_sats) : 'Balance unavailable — not zero');
  text('free-sats', safeSats(o?.confirmed_unreserved_sats));
  text('reserved-sats', safeSats(o?.confirmed_reserved_sats));
  text('pending-sats', safeSats(o?.pending_sats));
  text('lightning-sats', ln?.state === 'reported' ? `${safeSats(ln.local_sats)}*` : 'Unavailable');
  $('lightning-sats').title = ln?.state === 'reported' ? `${ln.local_msat} msat · ${ln.channel_count} channels · sats rounded down for display; not payment capacity` : 'No valid channel-balance observation';
  text('balance-updated', b.observed_ms ? `${fresh ? 'Observed' : 'Last known'} ${new Date(b.observed_ms).toLocaleTimeString()} · block ${b.height ?? '—'}` : explain(b.reason || 'Waiting for the supervised wallet reader'));
  const total = o?.total_sats || '0';
  const free = o ? geometry(o.confirmed_unreserved_sats, total) : 0;
  const reserved = o ? geometry(o.confirmed_reserved_sats, total) : 0;
  const pending = o ? geometry(o.pending_sats, total) : 0;
  for (const [id, x, w] of [['bar-free', 0, free], ['bar-reserved', free, reserved], ['bar-pending', free + reserved, pending]]) {
    $(id).setAttribute('x', String(x * 10)); $(id).setAttribute('width', String(w * 10));
  }
  const c = b.capacity;
  text('capacity-note', c ? `${safeSats(c.percentage_base_sats)} allocatable after fee allowance · ${safeSats(c.reserve_sats)} reserve floor kept in untouched outputs. ${c.reason !== 'none' ? `Constraint: ${label(c.reason)}. ` : ''}Lightning is excluded; balances are not a statement of treasury ownership.` : 'No current allocation capacity. Wallet errors are not shown as zero balances.');
  renderDraft();
}
function details(data) {
  const dl = $('review-details'); dl.replaceChildren();
  $('review-empty').hidden = Boolean(data); dl.hidden = !data;
  if (!data) {
    text('destination-account', 'Verified during preview'); text('destination-address', 'No address selected by the browser');
    pill('plan-stage', 'Draft', 'neutral'); return;
  }
  text('destination-account', `Coinstore account ${data.exchange_uid ?? '—'} · Bitcoin mainnet`);
  text('destination-address', data.address);
  pair(dl, 'Allocation', `${safeSats(data.amount_sats)} · ${btcText(data.amount_sats)} BTC`);
  pair(dl, data.fee_sats == null ? 'Maximum fee · not a quote' : 'Verified transaction fee', safeSats(data.fee_sats ?? data.max_fee_sats));
  pair(dl, 'Protected reserve', safeSats(data.reserve_sats));
  if (data.expires_ms) pair(dl, 'Approval expiry', new Date(data.expires_ms).toLocaleString());
  pill('plan-stage', data.state === 'prepared' ? 'Prepared · not sent' : data.mode === 'preview_only' ? 'Preview verified' : label(data.state), ['prepared_unverified', 'broadcast_unknown', 'prepare_unknown', 'discard_pending'].includes(data.state) ? 'warning' : 'good');
}
function renderFlow() {
  const phase = state.topup.state;
  const progress = phase === 'credited' ? 4 : phase === 'awaiting_exchange_deposit' ? 3 : phase === 'prepared' ? 2 : state.preview ? 1 : 0;
  ['flow-plan', 'flow-prepare', 'flow-send', 'flow-credit'].forEach((id, i) => { $(id).dataset.state = i + 1 < progress ? 'done' : i + 1 === progress ? 'current' : 'pending'; });
  if (['broadcast_unknown', 'broadcast_pending'].includes(phase)) $('flow-send').dataset.state = 'unknown';
}
function showTopup(t) {
  const oldHash = state.topup.approval_hash;
  state.topup = t || { state: 'unavailable' };
  if (oldHash !== state.topup.approval_hash || state.topup.state !== 'prepared') $('approved').checked = false;
  text('deposit-state', label(state.topup.state));
  $('deposit-card').dataset.tone = PENDING_CREDIT.has(state.topup.state) ? 'warning' : state.topup.state === 'credited' ? 'good' : 'neutral';
  text('deposit-meta', state.topup.id ? `Operation ${state.topup.id.slice(0, 12)}…` : 'No transfer requested');
  const dl = $('transfer-details'); dl.replaceChildren();
  if (state.topup.id) {
    pair(dl, 'Operation / request', `${state.topup.id} / ${state.topup.request_id ?? '—'}`);
    pair(dl, 'Destination', state.topup.address);
    pair(dl, 'Amount / fee', `${safeSats(state.topup.amount_sats)} / ${safeSats(state.topup.fee_sats)}`);
    pair(dl, 'Transaction ID', state.topup.txid);
    if (state.topup.last_error) pair(dl, 'Last error', JSON.stringify(state.topup.last_error));
  }
  if (!TERMINAL.has(state.topup.state) && state.topup.id) details(state.topup);
  else if (!state.preview && state.topup.id) details(state.topup);
  let message = 'Broadcast is not exchange credit. This page does not authorize recurring wallet top-ups.';
  if (PENDING_CREDIT.has(state.topup.state)) message = 'Broadcast attempted. Do not repeat the withdrawal. The monitor verifies exchange credit; an uncertain broadcast remains pending.';
  else if (state.topup.state === 'prepared') message = 'Inputs reserved; nothing broadcast. Verify the final destination, amount and fee before approval.';
  else if (state.topup.state === 'credited') message = 'Coinstore deposit credit verified. Only an already-enabled replenisher can use available exchange BTC under its saved limits.';
  else if (['preparing', 'prepare_unknown', 'prepared_unverified', 'discard_pending'].includes(state.topup.state)) message = 'Preparation needs reconciliation. Do not reset its journal or retry with a new ID. Only a known unbroadcast preparation may be discarded.';
  text('settlement-note', message); renderFlow(); renderDraft(); controls();
}
function drawStatus(s) {
  state.status = s; showTopup(s.topup);
  for (const [prefix, worker] of [['maker', s.damage_maker], ['refill', s.btc_refill]]) {
    const v = workerView(worker); text(`${prefix}-state`, v.title); $(`${prefix}-card`).dataset.tone = v.tone;
  }
  text('maker-meta', `${s.damage_maker?.active_orders ?? '—'} strategy orders · ${s.damage_maker?.failures ?? '—'} failures`);
  const pending = s.btc_refill?.pending_orders?.length || 0;
  const blocked = s.btc_refill?.state === 'blocked' || s.btc_refill?.cleanup === 'pending';
  text('refill-meta', blocked ? `${pending} unresolved order${pending === 1 ? '' : 's'} · ${label(s.btc_refill.reason)}` : `${label(s.btc_refill?.funding?.reason || s.btc_refill?.reason || 'existing_policy_unchanged')}`);
  $('risk-banner').hidden = !blocked;
  text('risk-title', pending ? 'BTC replenishment is blocked — adding funds will not resolve it' : 'BTC replenishment needs attention');
  text('risk-text', pending ? `${pending} unresolved submission${pending === 1 ? '' : 's'}. Keep its journal and pause intact. DAMAGE quoting and manual allocation are separate operations.` : `Worker reason: ${label(s.btc_refill?.reason)}. Inspect diagnostics before changing its policy.`);
  text('funding-note', blocked ? 'BTC → USDT is paused/blocked. A deposit will not resume that worker or clear its unknown order.' : 'Deposited BTC can be used only by an enabled replenisher. Existing maker budgets remain unchanged.');
  // A human decision permits progress; it is not a terminal venue receipt.
  const quarantined = s.btc_refill?.quarantined_order_count || 0;
  if (quarantined > 0) {
    $('risk-banner').hidden = false;
    $('refill-card').dataset.tone = 'warning';
    text('risk-title', blocked ? 'BTC replenishment needs review — quarantined risk remains' : 'BTC recovery approved — unknown-order risk retained');
    text('risk-text', `${quarantined} legacy submission${quarantined === 1 ? '' : 's'} remain unverified. ${s.btc_refill.quarantined_btc_hold} BTC is held out of future replenishment sizing. No cancellation or rejection has been inferred.`);
    if (!blocked) text('refill-meta', `${label(s.btc_refill?.state)} · ${quarantined} operator-accepted unknown outcome${quarantined === 1 ? '' : 's'}`);
  }
  // A recorded venue refusal is not an unresolved submission. Keep a separate
  // legacy quarantine warning, but show the actual actionable trading blocker.
  const apiDenied = s.btc_refill?.api_trading?.state === 'denied';
  if (apiDenied) {
    $('risk-banner').hidden = false;
    $('refill-card').dataset.tone = 'warning';
    text('refill-state', 'API trading unavailable');
    text('refill-meta', `Coinstore 3130 · ${pending} unresolved order${pending === 1 ? '' : 's'}`);
    text('risk-title', 'Coinstore rejected BTCUSDT API trading');
    const retained = quarantined > 0
      ? ` The separate legacy hold of ${s.btc_refill.quarantined_btc_hold} BTC remains; its outcome is still unknown.` : '';
    text('risk-text', `The recorded placement was refused. Keep BTC replenishment paused and ask Coinstore to confirm API access for this pair and account.${retained}`);
    text('funding-note', 'Adding BTC or changing quote size cannot remove an exchange API restriction. Node allocation and DAMAGE quoting are separate.');
  }
  const monitor = s.monitor;
  text('monitor-state', monitor?.running ? (monitor.last_error && monitor.last_error !== 'none' ? 'Check failed' : monitor.busy ? 'Checking credit' : 'Monitoring') : 'Not running');
  $('monitor-card').dataset.tone = monitor?.running && monitor.last_error === 'none' ? 'good' : 'warning';
  text('monitor-meta', monitor?.last_check_ms ? `Last check ${new Date(monitor.last_check_ms).toLocaleTimeString()}` : 'Read-only; no wallet spending');
  const route = s.network_route;
  pill('route-pill', route?.effective === 'direct' ? `Direct · ${route.source}` : route?.effective === 'socks5' ? 'SOCKS5' : 'Route unknown', route?.effective === 'direct' ? 'good' : 'warning');
  diagnostics();
}
function diagnostics() {
  // Do not place approval hashes in diagnostic output or persistent storage.
  text('diagnostics', JSON.stringify({ status: state.status, node_balance: state.balance }, (k, v) => k === 'approval_hash' ? '[redacted]' : v, 2));
}
async function api(action, body) {
  const ctl = new AbortController(); const timer = setTimeout(() => ctl.abort(), action === 'balance' || action === 'status' ? 15000 : 120000);
  try {
    const r = await fetch(`${API}/${action}`, { method: body === undefined ? 'GET' : 'POST', credentials: 'same-origin', cache: 'no-store',
      headers: body === undefined ? { Accept: 'application/json' } : { Accept: 'application/json', 'Content-Type': 'application/json', 'X-Damage-Settings-Action': '1' },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }), signal: ctl.signal });
    const contentType = r.headers.get('content-type') || '';
    if (!/^(application\/json|application\/[a-z0-9.+-]+\+json)(?:\s*;|$)/i.test(contentType)) {
      if (r.status === 401 || r.status === 403) {
        throw new Error(`${action}: HTTP ${r.status}, access denied. Check your node-admin session and same-origin/CSRF configuration.`);
      }
      throw new Error(`${action}: HTTP ${r.status}, expected JSON but received ${contentType || 'no Content-Type'}. Check the API route, login redirect or reverse proxy.`);
    }
    let result;
    try { result = await r.json(); }
    catch { throw new Error(`${action}: HTTP ${r.status}, invalid JSON response.`); }
    if (r.status === 401 || r.status === 403) {
      throw new Error(`${action}: HTTP ${r.status}. ${explain(result?.error || 'Access denied; check your node-admin session and same-origin/CSRF configuration.')}`);
    }
    if (!result || typeof result !== 'object' || Array.isArray(result) || typeof result.ok !== 'boolean') {
      throw new Error(`${action}: HTTP ${r.status}, invalid treasury response envelope.`);
    }
    if (!r.ok || !result.ok) { if (result.topup) showTopup(result.topup); throw new Error(explain(result.error) || `HTTP ${r.status}`); }
    return result.data;
  } catch (e) {
    if (e.name === 'AbortError') throw new Error(action === 'balance' || action === 'status' ? 'Status read timed out. Data is unavailable, not zero.' : 'Request timed out. Refresh the existing operation; a mutation may still have completed. Do not blindly retry.');
    throw e;
  } finally { clearTimeout(timer); }
}
async function refreshStatus(announce = false) {
  if (state.readingStatus) return;
  state.readingStatus = true; controls();
  try {
    const s = await api('status'); state.statusOkay = true; drawStatus(s);
    $('account-access-help').hidden = true;
    if (state.requestIdError) notice(explain(state.requestIdError), 'error');
    else if (announce) notice('Status refreshed. Balance reads and preview do not reserve inputs or move funds.');
  } catch (e) {
    state.statusOkay = false;
    $('account-access-help').hidden = !/HTTP (401|403)|node_admin_required/.test(e.message);
    ['maker', 'refill', 'monitor', 'deposit'].forEach(p => { $(`${p}-card`).dataset.tone = 'warning'; text(`${p}-state`, 'Status unavailable'); });
    notice(e.message, 'error');
  } finally { state.readingStatus = false; controls(); }
}
async function refreshBalance() {
  const p = balanceLimits(), requestedKey = key(p), version = ++state.balanceRequest;
  try { uint(p.reserve_sats); uint(p.max_fee_sats); uint(p.minconf); }
  catch { state.balanceKey = ''; renderDraft(); return; }
  state.balanceBusy = true; controls();
  try {
    const b = await api('balance', p);
    if (version !== state.balanceRequest || key(balanceLimits()) !== requestedKey) return;
    state.balance = b; state.balanceAt = performance.now(); state.balanceKey = requestedKey;
    renderBalance(b); diagnostics();
  } catch (e) {
    if (version !== state.balanceRequest) return;
    state.balance = { ...(state.balance || {}), state: state.balance?.onchain ? 'stale' : 'unavailable', allocation_eligible: false, reason: e.message };
    renderBalance(state.balance); diagnostics();
  } finally { if (version === state.balanceRequest) { state.balanceBusy = false; controls(); } }
}
async function action(name, payload) {
  if (state.requestIdError) { notice(explain(state.requestIdError), 'error'); return; }
  if (state.busy) return;
  state.busy = true; controls();
  try {
    const data = await api(name, payload);
    if (name === 'preview') {
      state.preview = data; state.previewKey = key(payload); details(data); renderFlow();
      notice('Verified preview ready. Prepare to inspect the exact transaction fee; no transfer has been authorized.');
    } else {
      state.preview = null; showTopup(data);
      notice(name === 'prepare' ? 'Inputs reserved; nothing broadcast. Review the exact account, address, amount and fee.' : name === 'confirm' ? 'Broadcast attempted. Follow this operation until exchange credit is verified.' : name === 'discard' ? 'Unbroadcast preparation discarded.' : 'Exchange credit checked.', name === 'confirm' ? 'warning' : 'info');
    }
  } catch (e) { notice(e.message, 'error'); }
  finally { state.busy = false; await refreshStatus(false); if (name !== 'preview') await refreshBalance(); controls(); }
}
function invalidate() { state.preview = null; state.previewKey = ''; $('approved').checked = false; details(null); renderDraft(); renderFlow(); }
function setUnit(unit, clear = true) {
  $('unit').value = unit; text('amount-unit', unit === 'percent' ? '%' : unit);
  document.querySelectorAll('[data-unit]').forEach(b => b.setAttribute('aria-pressed', String(b.dataset.unit === unit)));
  if (clear) $('amount').value = ''; invalidate();
}
let balanceDebounce;
$('allocation-fields').addEventListener('input', e => {
  if (e.target.id === 'allocation-range') return;
  invalidate();
  if (['reserve-sats', 'fee-sats', 'minconf'].includes(e.target.id)) {
    state.balanceKey = ''; ++state.balanceRequest; state.balanceBusy = false;
    clearTimeout(balanceDebounce); balanceDebounce = setTimeout(refreshBalance, 350);
  }
});
document.querySelectorAll('[data-unit]').forEach(b => b.addEventListener('click', () => { setUnit(b.dataset.unit); $('amount').focus(); }));
document.querySelectorAll('[data-percent]').forEach(b => b.addEventListener('click', () => {
  setUnit('percent'); $('amount').value = b.dataset.percent; invalidate();
}));
$('allocation-range').addEventListener('input', () => {
  const v = BigInt($('allocation-range').value); setUnit('percent', false);
  $('amount').value = `${v / 10n}${v % 10n ? `.${v % 10n}` : ''}`; invalidate();
});
$('allocation-form').addEventListener('submit', e => { e.preventDefault(); if (!$('preview').disabled) action('preview', formRequest()); });
$('prepare').addEventListener('click', () => { if (!$('prepare').disabled) action('prepare', formRequest()); });
$('approved').addEventListener('change', controls);
$('confirm').addEventListener('click', () => {
  if (!$('confirm').disabled && !state.busy && state.topup.state === 'prepared' && $('approved').checked)
    action('confirm', { id: state.topup.id, approval_hash: state.topup.approval_hash, approved: true });
});
$('discard').addEventListener('click', () => { if (!$('discard').disabled) action('discard', { id: state.topup.id }); });
$('check-credit').addEventListener('click', () => { if (!$('check-credit').disabled) action('refresh', { id: state.topup.id }); });
$('refresh-status').addEventListener('click', async () => { await refreshStatus(true); await refreshBalance(); });
$('new-allocation').addEventListener('click', () => {
  if ($('new-allocation').disabled) return;
  try { requestId = newId(); rememberId(); invalidate(); }
  catch (e) { state.requestIdError = e.message; notice(explain(e.message), 'error'); controls(); return; }
  notice('New request ID created. Choose, preview and approve separately; no funds moved.');
});
// Bootstrap owns module-load failures; request failures are rendered by the
// independently bounded status/balance readers. Signal before awaiting I/O.
controls();
window.dispatchEvent(new Event('treasury:ready'));
await Promise.all([refreshStatus(true), refreshBalance()]);
setInterval(() => { if (!state.busy && !document.hidden) { refreshStatus(false); if (!state.balanceBusy) refreshBalance(); } }, 10000);
setInterval(() => {
  if (!document.hidden) {
    if (state.balance?.state === 'ready' && !freshBalance() && !state.balanceBusy) renderBalance(state.balance);
    controls();
  }
}, 1000);
