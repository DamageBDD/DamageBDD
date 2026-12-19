// One account read and one writer for the toolbar, Wallet and Settings.
(function (g) {
  'use strict';

  const $ = id => document.getElementById(id);
  const assets = [
    ['damage', 'balanceAmount', 'DAMAGE'],
    ['ae', 'aeBalance', 'AE'],
    ['sats', 'satsBalance', 'sat']
  ];
  const session = () => g.TokenManager?.session?.() || null;
  const walletOpen = () => (g.dashboardNavigation?.activePanel || g.location.hash.slice(1)) === 'wallet-tab';
  const wantsSessions = () => walletOpen() && g.TokenManager?.can?.('nwc') === true;
  let owner = null;
  let pending = null;
  let last = null;
  let retryTimer;

  // Never round a JSON number which has already lost precision. Prefer the
  // server's exact atomic strings, including for fractions of one satoshi.
  function integer(value) {
    if (typeof value !== 'string' && !Number.isSafeInteger(value)) return null;
    return /^\d+$/.test(String(value)) ? BigInt(value).toString() : null;
  }

  function units(raw, decimals) {
    if (raw == null) return null;
    const padded = raw.padStart(decimals + 1, '0');
    const whole = padded.slice(0, -decimals);
    const fraction = padded.slice(-decimals).replace(/0+$/, '');
    return fraction ? whole + '.' + fraction : whole;
  }

  // The public Node Wallet dialog is independent of the signed-in account.
  // Older nodes send human-readable AE and DAMAGE without atomic strings.
  function nodeBalanceLabels(data) {
    const decimal = (amount, digits) => typeof amount === 'number' &&
      Number.isFinite(amount) && amount >= 0
      ? amount.toLocaleString(undefined, {maximumFractionDigits: digits}) : 'Unavailable';
    const asset = (key, digits) => key + '_raw' in data
      ? units(integer(data[key + '_raw']), digits) ?? 'Unavailable'
      : decimal(data[key + '_balance'], digits);
    const btc = data.btc_balance;
    const sats = key => {
      if (btc == null || btc.available === false) return 'Unavailable';
      const amount = units(integer(btc[key + '_msat']), 3) ??
        integer(btc[key + '_sats'] ?? (key === 'total' ? btc : null));
      return amount == null ? 'Unavailable' : amount + ' sats';
    };
    return {damage: asset('damage', 8), ae: asset('ae', 18),
      onchain: sats('onchain'), channel: sats('channel'), total: sats('total')};
  }

  function normalise(body, address) {
    if (!body || (body.status && !['ok', 'partial'].includes(body.status))) {
      throw new Error('Balance request failed');
    }
    if ((body.address ?? body.id) !== address) {
      throw Object.assign(new Error('Balance account mismatch'), {type: 'identity'});
    }
    const damageRaw = body.damage_available === false ? null :
      integer(body.damage_raw ?? body.damage ?? body.amount ?? body.hits);
    const aeRaw = body.ae_available === false ? null :
      integer(body.ae_raw ?? body.ae ?? body.aettos ?? body.ae_amount);
    const msats = body.sats_available === false ? null :
      integer(body.balance_msat_raw ?? body.balance_msat ?? body.msats ?? body.ledger?.balance_msat);
    return {
      pubkey: address, damageRaw, aeRaw, msats,
      damage: units(damageRaw, 8), ae: units(aeRaw, 18), sats: units(msats, 3),
      stale: body.stale === true, source: body.source, ageMs: body.age_ms,
      cachedAtMs: body.cached_at_ms, updatedAtMs: body.updated_at_ms, raw: body
    };
  }

  async function getJson(path, opts) {
    const controller = opts.controller || new AbortController();
    const timer = setTimeout(() => controller.abort(), opts.timeoutMs ?? 10000);
    try {
      const base = String(opts.apiBase || '').replace(/\/$/, '');
      const response = await fetch(base + path, {
        method: 'GET', credentials: opts.credentials || 'include', cache: 'no-store',
        mode: 'same-origin', redirect: 'error', signal: controller.signal,
        headers: {Accept: 'application/json', ...opts.headers}
      });
      if (!response.ok) throw Object.assign(new Error('HTTP ' + response.status), {status: response.status});
      return await response.json(); // Keep the deadline active through the body read.
    } finally {
      clearTimeout(timer);
    }
  }

  const safe = fn => async (...args) => {
    try {
      return {ok: true, value: await fn(...args)};
    } catch (error) {
      const timeout = error.name === 'AbortError';
      return {ok: false, error: {
        type: timeout ? 'timeout' : error.type || 'request', status: error.status,
        message: timeout ? 'Balance request timed out' : error.message
      }};
    }
  };

  const fetchAllBalances = safe(async (address, opts = {}) => {
    if (!address || address === 'ak_...') throw new Error('Account required');
    const query = new URLSearchParams();
    if (opts.force) query.set('refresh', 'true');
    if (opts.includeSessions) query.set('include_sessions', 'true');
    const body = await getJson('/accounts/balance' + (query.size ? '?' + query : ''), opts);
    const value = normalise(body, address);
    if (value.damage == null && value.ae == null && value.sats == null) {
      throw new Error('No wallet source is available');
    }
    return value;
  });

  function setAddress(address, preserve) {
    const el = $('balanceAddress');
    if (!el) return;
    if (!address) {
      delete el.dataset.pubkey;
      el.textContent = '—';
      el.title = '';
      return;
    }
    el.title = el.dataset.pubkey = address;
    if (!preserve) el.textContent = el.dataset.keepFullAddress || address.length <= 18
      ? address : address.slice(0, 8) + '…' + address.slice(-6);
  }

  function setBusy(busy) {
    for (const id of ['balanceRefreshBtn', 'wallet-page-refresh']) {
      const button = $(id);
      if (!button) continue;
      button.disabled = busy;
      if (busy) button.setAttribute('aria-busy', 'true');
      else button.removeAttribute('aria-busy');
    }
  }

  function render(value, failed = false) {
    const stale = value && (failed || value.stale);
    const ledgerExpected = owner?.capabilities.nwc && value?.raw.configured !== false;
    const partial = value && (value.damage == null || value.ae == null || (ledgerExpected && value.sats == null));
    const when = value?.updatedAtMs ? new Date(value.updatedAtMs).toLocaleTimeString() : '';
    const state = stale ? 'stale' : failed ? 'unavailable' : !value ? 'pending' : partial ? 'partial' : 'current';
    const message = stale ? 'Showing last known balances. Refresh to retry.' :
      failed ? 'Balances unavailable. Refresh to retry.' :
      partial ? 'Some balances are unavailable.' : '';
    for (const [name, id, symbol] of assets) {
      const amount = value?.[name];
      const text = amount ?? (value || failed ? 'Unavailable' : '—');
      const full = amount == null ? text : text + ' ' + symbol;
      const card = document.querySelector(`[data-wallet-balance="${name}"]`);
      card?.classList.toggle('long-amount', text.length > 12);
      for (const el of [$(id), card, $('account-balance-' + name)]) {
        if (!el) continue;
        el.textContent = el.id === 'account-balance-' + name ? full : text;
        el.title = stale && amount != null ? full + ' · Last known ' + when : full;
        el.classList.toggle('is-stale', Boolean(stale && amount != null));
      }
    }
    if ($('balanceDiv')) $('balanceDiv').dataset.state = state;
    const status = $('wallet-balance-status');
    if (status) {
      status.textContent = message || (when ? 'Updated ' + when : owner ? 'Loading balances…' : '');
      status.dataset.state = state;
    }
    const badge = $('account-wallet-status');
    if (badge) {
      badge.textContent = state;
      badge.dataset.tone = state === 'current' ? 'success' : 'warning';
    }
    const count = value?.raw.session_count;
    if ($('account-nwc-count')) $('account-nwc-count').textContent = count ?? '—';
    const summary = $('wallet-nwc-summary');
    if (summary) summary.textContent = !owner ? '—' : !owner.capabilities.nwc ? 'Managed account required for NWC' :
      value?.raw.configured === false ? 'NWC ledger not configured' :
      !value && !failed ? 'Checking NWC…' : count == null ? 'NWC ledger unavailable' :
      count + ' NWC connection' + (count === 1 ? '' : 's');
  }

  function reset(next) {
    pending?.controller.abort();
    clearTimeout(retryTimer);
    pending = last = null;
    owner = next;
    setBusy(false);
    setAddress(next?.address);
    render(null);
    document.dispatchEvent(new Event('damage:balances-cleared'));
  }

  async function updateAllBalances(address, opts = {}) {
    const current = session();
    if (owner !== current) reset(current);
    if (!current || (address && address !== current.address)) {
      return {ok: false, error: {type: 'identity', message: 'No matching signed-in account'}};
    }

    const includeSessions = wantsSessions();
    if (pending) {
      // A settlement that arrived during a read needs a new observation.
      if (opts.afterMutation || (opts.force && !pending.force)) pending.forceNext = true;
      return pending.promise;
    }
    if (!opts.force && !opts.afterMutation && last && Date.now() - last.at < 4000 &&
        (!includeSessions || last.includeSessions)) return last.result;

    clearTimeout(retryTimer);
    const job = {controller: new AbortController(), force: Boolean(opts.force || opts.afterMutation), includeSessions};
    pending = job;
    setAddress(current.address, opts.preserveAddressText);
    setBusy(true);
    job.promise = (async () => {
      try {
        for (;;) {
          const result = await fetchAllBalances(current.address, {...opts, ...job});
          if (pending !== job || session() !== current) {
            if (pending === job) reset(session());
            return {ok: false, error: {type: 'superseded'}};
          }
          const denied = !result.ok && (result.error.type === 'identity' ||
            [401, 403].includes(result.error.status));
          if (job.forceNext && !denied) {
            job.forceNext = false;
            job.force = true;
            job.includeSessions = wantsSessions();
            job.controller = new AbortController();
            continue;
          }
          if (!result.ok) {
            if (denied) reset(current);
            else if (last) last.at = 0;
            render(last?.result.value, true);
            document.dispatchEvent(new Event('damage:balances-failed'));
            return result;
          }
          const {value} = result;
          const age = Math.max(0, Number(value.ageMs) || 0);
          last = {at: value.stale ? 0 : Date.now() - age, result, includeSessions: job.includeSessions};
          render(value);
          document.dispatchEvent(new CustomEvent('damage:balances-updated', {detail: value}));
          // A tab opened during the toolbar read. Paint balances immediately,
          // then request the already-cached session details for that panel.
          if (!job.includeSessions && wantsSessions() && pending === job) {
            job.includeSessions = true;
            job.force = false;
            continue;
          }
          // The server can invalidate an in-flight observation on debit/credit.
          if (value.stale && !opts.retried) {
            retryTimer = setTimeout(() => updateAllBalances(current.address, {force: true, retried: true}), 500);
          }
          return result;
        }
      } finally {
        if (pending === job) {
          pending = null;
          setBusy(false);
        }
      }
    })();
    return job.promise;
  }

  const updateDashboardBalances = (opts = {}) => updateAllBalances(null, opts);
  const refresh = () => updateDashboardBalances({force: true});
  const afterMutation = () => updateDashboardBalances({afterMutation: true});
  function bootDashboardBalanceFetch() {
    if (bootDashboardBalanceFetch.started) return;
    bootDashboardBalanceFetch.started = true;
    const run = () => {
      if (owner !== session()) reset(session());
      if (owner && !document.hidden) void updateDashboardBalances();
    };
    function bind() {
      if (!$('balanceAmount') && !$('wallet-tab') && !$('account-wallet-status')) return;
      $('balanceRefreshBtn')?.addEventListener('click', refresh);
      $('wallet-page-refresh')?.addEventListener('click', refresh);
      for (const event of ['auth:changed', 'damage:dashboard-loaded', 'damage:wallet-connected']) {
        document.addEventListener(event, run);
      }
      document.addEventListener('damage:panelchange', event => {
        if (['wallet-tab', 'settings-tab'].includes(event.detail?.id)) run();
      });
      document.addEventListener('balance:refresh', afterMutation);
      document.addEventListener('visibilitychange', run);
      g.addEventListener('pageshow', run);
      g.setInterval(() => { if (walletOpen()) run(); }, 30000);
      run();
    }
    if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', bind, {once: true});
    else bind();
  }

  g.fetchAllBalances = fetchAllBalances;
  g.fetchNodeBalances = safe((opts = {}) => getJson('/api/node/balances', opts));
  g.nodeBalanceLabels = nodeBalanceLabels;
  g.updateAllBalances = updateAllBalances;
  g.updateDashboardBalances = updateDashboardBalances;
  g.refreshDashboardBalances = refresh;
  g.bootDashboardBalanceFetch = bootDashboardBalanceFetch;
  bootDashboardBalanceFetch();
})(window);
