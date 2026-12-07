/* Node wallet: exact integer balance views and explicitly reviewed channel funding.
 * No external chart library, automatic funding, fee-cap claims or POST retries.
 */
const API = '/api/node_admin/wallet/channel';
const MAX_CHANNEL = 16777215n;
const PENDING_KEY = 'damage.wallet.channel.pending.v1';
const escape = value => String(value ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const short = value => typeof value === 'string' && value.length > 28 ? `${value.slice(0, 14)}…${value.slice(-10)}` : (value || 'Unknown peer');

export function nat(value) {
  if (typeof value === 'bigint') return value >= 0n ? value : null;
  if (typeof value === 'number') return Number.isSafeInteger(value) && value >= 0 ? BigInt(value) : null;
  if (typeof value !== 'string' || !/^[0-9]{1,22}$/.test(value)) return null;
  return BigInt(value);
}
export function sats(value) {
  const n = nat(value);
  return n === null ? 'Unknown' : `${n.toLocaleString('en-US')} sats`;
}
function rawMsat(value) {
  return typeof value === 'string' && /^[0-9]{1,22}msat$/.test(value) ? nat(value.slice(0, -4)) : nat(value);
}
export function msats(value) {
  const n = rawMsat(value);
  if (n === null) return 'Unknown';
  const fraction = (n % 1000n).toString().padStart(3, '0').replace(/0+$/, '');
  return `${(n / 1000n).toLocaleString('en-US')}${fraction ? '.' + fraction : ''} sats`;
}
export function percent(part, total) {
  const p = nat(part), t = nat(total);
  if (p === null || t === null || t === 0n || p > t) return null;
  return Number(p * 1000n / t) / 10;
}
export function budget(available, holdback, allowance, amount) {
  const a = nat(available), h = nat(holdback), f = nat(allowance), n = nat(amount);
  const known = a !== null && h !== null && f !== null && f > 0n;
  const max = known ? (a > h + f ? a - h - f : 0n) : null;
  return {known, max, affordable: known && n !== null && n >= 546n && n <= MAX_CHANNEL && n <= max};
}
export function channelModel(row) {
  const capacity = rawMsat(row.total_msat), local = rawMsat(row.to_us_msat);
  const connected = row.peer_connected === true || (row.peer_connected === undefined && row.connected === true);
  const active = row.state === 'CHANNELD_NORMAL' && connected;
  return {id: row.peer_id, name: row.alias || short(row.peer_id), state: row.state || 'Unknown state',
    connected, active, capacity, local, localPercent: percent(local, capacity),
    sendable: active ? rawMsat(row.spendable_msat) : 0n,
    receivable: active ? rawMsat(row.receivable_msat) : 0n,
    potentialSendable: rawMsat(row.spendable_msat), potentialReceivable: rawMsat(row.receivable_msat)};
}
export function allocationModel(summary) {
  const probe = summary?.sources?.listfunds;
  const on = summary?.balances?.onchain || {};
  const rows = probe?.data?.channels;
  const values = [on.confirmed_spendable_sats, on.reserved_sats, on.unconfirmed_sats, on.immature_sats].map(nat);
  const onchainKnown = probe?.ok === true && on.source_available === true && values.every(v => v !== null);
  const channelsKnown = probe?.ok === true && Array.isArray(rows) && rows.every(c =>
    c && c.state === 'CHANNELD_NORMAL' && rawMsat(c.our_amount_msat) !== null);
  const available = onchainKnown ? values[0] * 1000n : null;
  const held = onchainKnown ? values.slice(1).reduce((a, b) => a + b, 0n) * 1000n : null;
  const local = channelsKnown ? rows.reduce((a, c) => a + rawMsat(c.our_amount_msat), 0n) : null;
  const complete = onchainKnown && channelsKnown;
  return {available, held, local, complete, total: complete ? available + held + local : null};
}
export function discoveryPath(amount) {
  if (amount === undefined || amount === null || amount === '') return '/api/node_admin/best_peers';
  const n = nat(amount);
  return n !== null && n > 0n && n <= MAX_CHANNEL ? `/api/node_admin/best_peers?amount_sats=${n}` : null;
}
function discoveryDetails(data) {
  const d = data?.diagnostics;
  const counts = d ? `<p>Connected peers: ${escape(d.connected_peers ?? 'Unknown')} · Gossip channel directions: ${escape(d.gossip_channel_directions ?? 'Unknown')} · Known nodes: ${escape(d.known_nodes ?? 'Unknown')} · Candidate nodes: ${escape(d.candidate_count ?? 'Unknown')}</p>` : '';
  const issues = Array.isArray(data?.issues) ? data.issues : [];
  return counts + issues.map(i => `<div class="wallet-inline-warning"><strong>${escape(i.source || 'CLN read')}</strong><p>${escape(i.message)}</p><p>${escape(i.impact)}</p><p>${escape(i.action)}</p></div>`).join('');
}
function peerValid(peer) { return /^(0[23][0-9a-fA-F]{64})(?:@[^\s]{1,255})?$/.test(peer); }
function meter(value, label, kind = 'local') {
  if (value === null) return `<div class="wallet-meter is-unknown" role="img" aria-label="${escape(label)}: unknown"></div>`;
  return `<div class="wallet-meter" role="meter" aria-label="${escape(label)}" aria-valuemin="0" aria-valuemax="100" aria-valuenow="${value}"><span class="wallet-meter-${kind}" style="width:${value}%"></span></div>`;
}
function allocationHtml(model) {
  const portions = [['Available on-chain', model.available, 'chain'], ['Pending / reserved', model.held, 'held'], ['Your local channel balance', model.local, 'local']];
  const first = percent(model.available, model.total) || 0;
  const held = percent(model.held, model.total) || 0;
  const ring = model.complete && model.total > 0n ? `conic-gradient(var(--wallet-info) 0% ${first}%,var(--wallet-warn) ${first}% ${first + held}%,var(--ws-accent) ${first + held}% 100%)` : '';
  return `<div class="wallet-ring ${!model.complete ? 'is-unknown' : ''}" ${ring ? `style="--wallet-ring-fill:${ring}"` : ''} role="img" aria-label="${model.complete ? 'Reported fund allocation; exact values follow' : 'Allocation incomplete; no complete percentage shown'}"><div><span>${model.complete ? 'REPORTED FUNDS' : 'PARTIAL VIEW'}</span><strong>${model.complete ? msats(model.total) : 'Unknown total'}</strong><small>${model.complete ? 'Receiving capacity excluded' : 'Check source health'}</small></div></div>
    <div class="wallet-allocation-legend">${portions.map(([name, value, kind]) => `<div class="wallet-legend-row"><span class="wallet-swatch wallet-swatch-${kind}" aria-hidden="true"></span><span>${name}</span><strong>${msats(value)}</strong></div>`).join('')}<p class="node-wallet-field-hint">${model.complete ? 'Reported balances, not a fee-adjusted liquidation value.' : 'No full allocation is drawn while observations are missing or a channel is opening/closing. This avoids counting a funding transition twice.'}</p></div>`;
}
function channelsHtml(rows) {
  return rows.map(row => {
    const c = channelModel(row);
    return `<article class="workspace-card wallet-channel-card"><div class="wallet-channel-title"><div><h3>${escape(c.name)}</h3><span class="wallet-mono">${escape(short(c.id))}</span></div><span class="wallet-state-pill" data-ok="${c.active}">${c.active ? 'Active' : c.connected ? 'Connected · not usable' : 'Offline / pending'}</span></div>
      <div class="wallet-channel-capacity"><span>Channel capacity</span><strong>${msats(c.capacity)}</strong></div>
      <div class="wallet-channel-ratio"><span>Your local share <strong>${c.localPercent === null ? 'Unknown' : `${c.localPercent}%`}</strong></span><span>${msats(c.local)}</span></div>${meter(c.localPercent, 'Local share of channel capacity')}
      <div class="wallet-channel-liquidity"><div><span>Currently sendable</span><strong>${msats(c.sendable)}</strong></div><div><span>Currently receivable</span><strong>${msats(c.receivable)}</strong></div></div>
      ${c.active ? '' : '<p class="wallet-inline-warning">Not currently usable. Accounting balances remain visible; reconnect or wait for the channel state to settle.</p>'}
      <details><summary>Channel details</summary><dl class="wallet-detail-list"><dt>Peer</dt><dd>${escape(c.id)}</dd><dt>Channel ID</dt><dd>${escape(row.channel_id || row.short_channel_id || 'Not assigned')}</dd><dt>CLN state</dt><dd>${escape(c.state)}</dd><dt>Reported sendable estimate</dt><dd>${msats(c.potentialSendable)}</dd><dt>Reported receivable estimate</dt><dd>${msats(c.potentialReceivable)}</dd></dl><p class="node-wallet-field-hint">Local share includes amounts that may be reserved or in flight. Sendable and receivable estimates are separate; neither is a guaranteed payment size.</p></details></article>`;
  }).join('');
}

export function initNodeWalletChannels() {
  if (typeof document === 'undefined') return false;
  const root = document.querySelector('[data-node-wallet-root]');
  if (!root || root.dataset.channelsInitialized) return false;
  root.dataset.channelsInitialized = 'true';
  const byId = id => document.getElementById(id);
  const form = byId('wallet-channel-form');
  if (!form) return false;
  let summary = null, observed = 0, review = null, busy = false, pending = null, revision = 0;
  try { pending = JSON.parse(sessionStorage.getItem(PENDING_KEY) || 'null'); } catch { /* Optional recovery hint only. */ }
  const fresh = () => summary && observed > 0 && Date.now() - observed < 60000;
  function inputs() {
    return {peer: byId('wallet-channel-peer').value.trim(), amount_sats: byId('wallet-channel-amount').value,
      holdback_sats: byId('wallet-channel-holdback').value, fee_allowance_sats: byId('wallet-channel-fee').value,
      feerate: byId('wallet-channel-feerate').value, announce: byId('wallet-channel-visibility').value === 'public'};
  }
  function available() {
    const on = summary?.balances?.onchain;
    return fresh() && summary?.sources?.listfunds?.ok === true && on?.source_available === true ? on.confirmed_spendable_sats : null;
  }
  function channelSourceOk() {
    const p = summary?.sources?.listpeerchannels;
    return p?.ok === true && Array.isArray(p.data?.channels);
  }
  function setMessage(message, tone = 'info') {
    const e = byId('wallet-channel-message'); e.textContent = message; e.dataset.tone = tone;
  }
  function invalidate() {
    revision++; review = null;
    byId('wallet-channel-review').hidden = true;
    byId('wallet-channel-confirm').checked = false;
    syncControls();
  }
  function syncControls() {
    const data = inputs(), estimate = budget(available(), data.holdback_sats, data.fee_allowance_sats, data.amount_sats);
    const blocked = busy || Boolean(pending);
    for (const e of form.querySelectorAll('input,select,button')) e.disabled = blocked;
    for (const button of form.querySelectorAll('[data-channel-amount]')) {
      const n = BigInt(button.dataset.channelAmount);
      button.disabled = blocked || estimate.max === null || n > estimate.max;
      button.title = estimate.max !== null && n > estimate.max ? 'Exceeds the current planning budget' : 'Example only; peer acceptance is not guaranteed';
    }
    byId('wallet-channel-preview').disabled = blocked || !fresh() || !channelSourceOk() || summary?.capabilities?.send_onchain !== true || !estimate.affordable || !peerValid(data.peer);
    const n = nat(data.amount_sats);
    byId('wallet-channel-discover').disabled = blocked || discoveryPath(data.amount_sats) === null;
    byId('wallet-channel-discover').title = 'Read local gossip without connecting or spending; an amount is optional.';
    byId('wallet-channel-connect').disabled = blocked || !peerValid(data.peer);
    byId('wallet-channel-open').disabled = blocked || !review || !fresh() || !byId('wallet-channel-confirm').checked;
    byId('wallet-channel-confirm').disabled = blocked || !review;
    const target = byId('wallet-channel-budget');
    target.innerHTML = `<div><span>Confirmed available</span><strong>${sats(available())}</strong></div><div><span>Less wallet holdback</span><strong>${sats(data.holdback_sats)}</strong></div><div><span>Less fee allowance · estimate</span><strong>${sats(data.fee_allowance_sats)}</strong></div><div class="wallet-budget-total"><span>Estimated maximum channel</span><strong>${sats(estimate.max)}</strong></div><p>${!fresh() ? 'A fresh wallet observation is required.' : !channelSourceOk() ? 'Channel source unavailable. Funding is blocked until existing channels can be checked.' : estimate.max === 0n ? 'Your holdback and fee allowance leave no channel budget.' : !estimate.affordable && n !== null ? 'This amount exceeds the estimate or is outside supported bounds.' : 'CLN still validates actual fees, its emergency reserve and the peer’s requirements.'}</p>`;
  }
  function renderSummary(next) {
    summary = next; observed = Date.now();
    invalidate();
    byId('wallet-allocation').innerHTML = allocationHtml(allocationModel(next));
    const p = next?.sources?.listpeerchannels;
    const known = p?.ok === true && Array.isArray(p.data?.channels);
    const rows = known ? p.data.channels : [];
    const normal = rows.filter(c => channelModel(c).active).length;
    const ln = next?.balances?.lightning || {};
    byId('wallet-channel-total').textContent = known ? `${rows.length} channels · ${normal} usable` : 'Source unavailable';
    byId('wallet-channel-list').innerHTML = !known ? '<div class="node-wallet-empty wallet-source-error"><h3>Channel data unavailable</h3><p>Zero active channels is not evidence that no channels exist. Funding is blocked until the channel source responds.</p><button type="button" class="workspace-button" data-node-wallet-open-tab="inspect">Inspect source health</button></div>' : !rows.length ? '<div class="node-wallet-empty wallet-channel-empty"><span class="wallet-empty-symbol" aria-hidden="true">↔</span><h3>No channels yet</h3><p>Your confirmed Bitcoin is still on-chain. Plan one channel to add outgoing Lightning capacity.</p><p>Start with a peer that accepts your budget. Receiving invoices needs incoming liquidity as well.</p></div>' : channelsHtml(rows);
    const sendable = known ? (!rows.length ? 0n : nat(ln.spendable_msat) ?? (nat(ln.spendable_sats) === null ? null : nat(ln.spendable_sats) * 1000n)) : null;
    const receivable = known ? (!rows.length ? 0n : nat(ln.receivable_msat) ?? (nat(ln.receivable_sats) === null ? null : nat(ln.receivable_sats) * 1000n)) : null;
    byId('wallet-liquidity').innerHTML = `<div class="wallet-liquidity-values"><div><span>↑ Sendable now</span><strong>${msats(sendable)}</strong></div><div><span>↓ Receivable now</span><strong>${msats(receivable)}</strong></div></div><div class="wallet-readiness"><strong>${known ? `${normal} usable / ${rows.length} total channels` : 'Channel source unavailable'}</strong><p>${!known ? 'Incoming and outgoing capacity are unknown, not zero. Inspect the failed CLN source.' : !rows.length ? 'On-chain funds are available separately. Opening a self-funded channel primarily provides outgoing capacity.' : 'Capacity estimates reflect connected, normal channels. Route availability and HTLC limits still apply.'}</p></div>`;
    syncControls();
  }
  async function request(path, body) {
    const controller = body ? null : new AbortController();
    const timer = controller ? setTimeout(() => controller.abort(), 25000) : null;
    try {
      const response = await fetch(path, {method: body ? 'POST' : 'GET', credentials: 'same-origin',
        headers: {accept: 'application/json', ...(body ? {'content-type': 'application/json'} : {})},
        ...(controller ? {signal: controller.signal} : {}),
        ...(body ? {body: JSON.stringify(body)} : {})});
      const raw = await response.text();
      let data;
      try { data = JSON.parse(raw); } catch { throw new Error(`Server returned an unreadable response (${response.status}).`); }
      if (!response.ok || data.ok === false) {
        const err = new Error(data.message || data.error || `Request failed (${response.status})`);
        err.data = data; err.status = response.status; throw err;
      }
      return data;
    } catch (error) {
      if (controller?.signal.aborted) throw new Error('Peer discovery timed out. No connection or funding was attempted. Check CLN read permissions, connectivity and gossip.');
      throw error;
    } finally { if (timer !== null) clearTimeout(timer); }
  }
  function displayReceipt(receipt) {
    const mount = byId('wallet-channel-receipt'); mount.hidden = false;
    mount.innerHTML = `<h3>${receipt.state === 'pending' ? 'Funding submitted · awaiting confirmations' : 'Funding outcome needs inspection'}</h3><p>${escape(receipt.message)}</p><dl class="wallet-detail-list"><dt>Operation key</dt><dd>${escape(receipt.idempotency_key)}</dd><dt>Peer</dt><dd>${escape(receipt.node_id || receipt.peer)}</dd>${receipt.txid ? `<dt>Funding transaction</dt><dd>${escape(receipt.txid)}</dd>` : ''}</dl><button type="button" class="workspace-button" data-node-wallet-open-tab="activity">Inspect activity</button> <button type="button" class="workspace-button" data-node-wallet-open-tab="inspect">Inspect CLN sources</button><p class="node-wallet-field-hint">Funding controls remain locked in this tab until you inspect the node. A timeout does not prove that funding failed.</p><button type="button" class="workspace-button" id="wallet-channel-unlock">I inspected the node; unlock planning</button>`;
    byId('wallet-channel-unlock').addEventListener('click', () => {
      if (!window.confirm('Only unlock after checking CLN channels and transactions. Do not fund the same peer again while the previous outcome is uncertain. Continue?')) return;
      pending = null; try { sessionStorage.removeItem(PENDING_KEY); } catch {}
      byId('wallet-channel-peer').value = ''; invalidate();
      setMessage('Planning unlocked. The previous receipt remains above; inspect any uncertain operation before another funding request.', 'warn');
      document.dispatchEvent(new CustomEvent('damage:walletrefresh'));
    });
  }
  function retainPending(receipt) {
    pending = receipt;
    try { sessionStorage.setItem(PENDING_KEY, JSON.stringify(receipt)); } catch { /* Server still owns operation identity. */ }
    displayReceipt(receipt);
  }
  byId('wallet-channel-connect').addEventListener('click', async () => {
    if (busy || pending) return;
    busy = true; syncControls(); setMessage('Connecting peer. No funds are being moved.');
    try { const data = await request(`${API}/connect`, {peer: inputs().peer}); setMessage(data.message, 'good'); }
    catch (error) { setMessage(error.message, 'bad'); }
    finally { busy = false; syncControls(); }
  });
  byId('wallet-channel-discover').addEventListener('click', async () => {
    if (busy || pending) return;
    const path = discoveryPath(inputs().amount_sats); if (!path) return;
    busy = true; syncControls(); setMessage('Reading local gossip. Discovery does not connect peers or fund channels.');
    try {
      const data = await request(path);
      if (!Array.isArray(data.best_peers) || !data.best_peers.every(p => p && peerValid(p.node_id))) throw new Error('Peer discovery returned an unsupported response.');
      byId('wallet-peer-candidates').innerHTML = discoveryDetails(data) + (data.best_peers.length ? `<h3>Candidate peers</h3><p class="node-wallet-field-hint">Ranking uses advertised network capacity, not verified incoming liquidity or a promise to accept this amount.</p>${data.best_peers.map(p => `<button type="button" class="wallet-peer-choice" data-peer="${escape(p.node_id)}"><strong>${escape(p.alias || short(p.node_id))}</strong><span>${escape(short(p.node_id))}</span><small>Advertised capacity ${msats(p.network_capacity_msat)} · Small-channel acceptance: unknown</small></button>`).join('')}` : '<p>No candidates. Check the discovery explanation above; a full known peer URI can be entered manually.</p>');
      setMessage(data.message || (data.best_peers.length ? 'Discovery complete. Select a peer, connect, then review funding.' : 'No peer candidates were returned; no funds were moved.'), data.best_peers.length && data.discovery_state !== 'partial' ? 'good' : 'warn');
    } catch (error) { byId('wallet-peer-candidates').innerHTML = discoveryDetails(error.data); setMessage(error.message, 'bad'); }
    finally { busy = false; syncControls(); }
  });
  byId('wallet-peer-candidates').addEventListener('click', event => {
    const button = event.target.closest('[data-peer]'); if (!button || busy || pending) return;
    byId('wallet-channel-peer').value = button.dataset.peer; invalidate();
    setMessage('Peer selected. Connect it before funding. Its advertised capacity is not incoming liquidity.');
  });
  form.addEventListener('click', event => {
    const button = event.target.closest('[data-channel-amount]'); if (!button || busy || pending) return;
    byId('wallet-channel-amount').value = button.dataset.channelAmount; invalidate();
  });
  form.addEventListener('input', invalidate); form.addEventListener('change', invalidate);
  form.addEventListener('submit', async event => {
    event.preventDefault(); if (busy || pending || byId('wallet-channel-preview').disabled) return;
    invalidate(); const data = inputs(), version = revision;
    busy = true; syncControls(); setMessage('Checking a fresh server-side funding budget…');
    try {
      const plan = await request(`${API}/preview`, data);
      if (version !== revision) return;
      if (plan.affordable_estimate !== true) { setMessage(plan.blocking_reason || 'Funding is blocked by the current node state.', 'warn'); return; }
      if (typeof crypto?.randomUUID !== 'function') throw new Error('A secure browser context is required to create an operation key.');
      review = {data, idempotency_key: `channel:${crypto.randomUUID()}`, created: Date.now()};
      byId('wallet-channel-review-details').innerHTML = `<dl class="wallet-detail-list"><dt>Peer</dt><dd>${escape(data.peer)}</dd><dt>Channel amount</dt><dd>${sats(data.amount_sats)}</dd><dt>Visibility</dt><dd>${data.announce ? 'Announced (public)' : 'Unannounced (private)'}</dd><dt>Fee policy</dt><dd>${escape(data.feerate)}</dd><dt>Holdback</dt><dd>${sats(data.holdback_sats)}</dd><dt>Estimated wallet remainder</dt><dd>${sats(plan.estimated_remaining_sats)}</dd></dl><p class="wallet-inline-warning">${escape(plan.warning)}</p>`;
      byId('wallet-channel-review').hidden = false;
      setMessage('Review ready. No funds have been moved. Changing an input invalidates this review.', 'good');
    } catch (error) { setMessage(error.message, 'bad'); }
    finally { busy = false; syncControls(); }
  });
  byId('wallet-channel-confirm').addEventListener('change', syncControls);
  byId('wallet-channel-open').addEventListener('click', async () => {
    if (busy || pending || !review || byId('wallet-channel-open').disabled) return;
    if (Date.now() - review.created > 60000) { invalidate(); setMessage('Review expired. Check a fresh funding plan.', 'warn'); return; }
    const intent = review; busy = true;
    // Persist before submission so reload/navigation cannot silently create a new request.
    retainPending({...intent.data, idempotency_key: intent.idempotency_key, state: 'unknown',
      message: 'A funding request is being submitted. Inspect the node before retrying if this page is interrupted.'});
    syncControls(); setMessage('Submitting once to CLN. Do not retry while the outcome is pending.');
    try {
      const receipt = await request(`${API}/open`, {...intent.data, confirmed: true, idempotency_key: intent.idempotency_key});
      if (receipt.state !== 'pending' || !/^[0-9a-fA-F]{64}$/.test(receipt.txid || '')) throw new Error('No trustworthy funding transaction was returned.');
      retainPending({...receipt, idempotency_key: intent.idempotency_key});
      setMessage(receipt.message, 'good');
    } catch (error) {
      const data = error.data;
      const safeRejection = data?.state === 'failed' || [400,401,403,409].includes(error.status) &&
        ['invalid_channel_request','confirmation_required','channel_funding_blocked','channel_funding_busy','idempotency_key_conflict'].includes(data?.error);
      if (safeRejection) {
        pending = null; try { sessionStorage.removeItem(PENDING_KEY); } catch {}
        byId('wallet-channel-receipt').hidden = true;
        setMessage(`${error.message}${data?.reason ? ' ' + (typeof data.reason === 'string' ? data.reason : JSON.stringify(data.reason)) : ''}`, 'bad');
      } else {
        retainPending({...intent.data, idempotency_key: intent.idempotency_key, state: 'unknown',
          message: data?.message || 'Funding outcome unknown. Do not retry. Inspect channels and transactions first.'});
        setMessage(pending.message, 'warn');
      }
    } finally {
      busy = false; invalidate();
      document.dispatchEvent(new CustomEvent('damage:walletrefresh'));
    }
  });
  document.addEventListener('damage:walletsummary', event => renderSummary(event.detail?.summary || {}));
  renderSummary(root.walletSnapshot || {});
  if (pending) displayReceipt(pending);
  syncControls();
  // A stale display never authorizes a spend; the server independently re-reads CLN.
  let wasFresh = Boolean(fresh());
  setInterval(() => {
    if (review && Date.now() - review.created > 60000) invalidate();
    const isFresh = Boolean(fresh());
    if (isFresh !== wasFresh) { wasFresh = isFresh; syncControls(); }
  }, 5000);
  return true;
}
if (typeof document !== 'undefined') {
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', initNodeWalletChannels, {once: true});
  else initNodeWalletChannels();
}
