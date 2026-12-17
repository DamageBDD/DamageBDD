// Admin-only observations. A snapshot represents one read of the local node.
const routes = {execute_feature: 'Execution', nwc_mint: 'NWC mint', other: 'Other', metrics: 'Metrics'};
const replies = ['queued', 'accepted', 'rejected', 'pending', 'unconfirmed', 'send_failed'];
const refs = {
  node_registry_ct: 'Node registry', owner: 'Operator account', registry_ct: 'Account registry',
  ledger_ct: 'Wallet ledger', admin: 'Ledger administrator', service_pubkey: 'Service public key',
  registration_tx: 'Operator registration', deployment_tx: 'Ledger deployment', binding_tx: 'Ledger binding'
};
const stamp = ms => Number.isSafeInteger(ms) && ms > 0 && ms <= 8.64e15
  ? new Date(ms).toISOString().replace('T', ' ').replace('Z', ' UTC') : '—';
const number = n => Number.isSafeInteger(n) && n >= 0 ? n.toLocaleString('en-US') : '—';
const duration = ms => number(ms) === '—' ? '—' : `${Math.floor(ms / 60000)}m ${Math.floor(ms / 1000) % 60}s`;
const name = str => typeof str === 'string' ? str.replaceAll('_', ' ').replace(/^./, c => c.toUpperCase()) : 'Unknown';

// Restrict downloads to documented API fields. Never copy page state, request headers or error bodies.
const fields = [
  'schema', 'observed_at_ms', 'instance', 'release', 'version', 'git_sha', 'build_env', 'runtime_modified', 'listener',
  'health', 'subscribed', 'required', 'configured', 'relays', 'url', 'state', 'attempts', 'retry_after_ms',
  'subscribed_at_ms', 'last_failure', 'replies', ...replies, 'wallet', 'gate', 'methods', 'spending_enabled', 'delivery',
  'metrics', 'available', 'challenges', 'payments', 'received_msat', 'redemptions', 'routes',
  ...Object.keys(routes), 'http_200', 'http_400', 'http_402', 'http_503', 'runs', 'ok', 'notok', 'error',
  'steps', 'success', 'fail', 'notfound', 'price', 'status', 'interval_ms', 'max_age_ms', 'refreshing',
  'price_updated_ms', 'price_age_ms', 'last_attempt_ms', 'last_success_ms', 'last_failure_ms',
  'history', 'relay_observations', 'started_ms', 'finished_ms', 'outcome', 'history_interval_ms', 'history_limit',
  'references', ...Object.keys(refs)
];

function el(tag, cls, ...children) {
  const node = document.createElement(tag);
  if (cls) node.className = cls;
  node.append(...children);
  return node;
}

function badge(status) {
  const node = el('span', 'ops-badge', name(status));
  node.dataset.tone = ['subscribed', 'healthy', 'success', 'fresh'].includes(status) ? 'good'
    : ['stopped', 'disabled', 'failure', 'stale', 'unavailable'].includes(status) ? 'error' : 'warn';
  return node;
}

function line(label, value) {
  return el('div', 'ops-line', el('span', '', label), el('strong', '', value));
}

function card(label, status, ...content) {
  return el('section', 'workspace-card',
    el('div', 'ops-row', el('h2', '', label), status), ...content);
}

function fold(label, ...content) {
  return el('details', '', el('summary', '', label), ...content);
}

function relayCard(listener, wallet) {
  const rows = listener.relays.map(r => {
    const details = r.state === 'subscribed' ? stamp(r.subscribed_at_ms) :
      [r.last_failure && name(r.last_failure), r.attempts > 0 && `${number(r.attempts)} attempt${r.attempts === 1 ? '' : 's'}`,
       r.retry_after_ms > 0 && `Retry in ${duration(r.retry_after_ms)}`].filter(Boolean).join(' · ');
    return el('div', 'ops-row ops-relay', el('div', '', el('strong', '', r.url),
      el('small', '', details)), badge(r.state));
  });
  const gate = {staged: 'Staged', acceptance_configured: 'Acceptance configured', legacy: 'Legacy', invalid: 'Invalid'};
  const spending = wallet.spending_enabled === false ? 'Disabled' : wallet.spending_enabled === true ? 'Enabled' : 'Unknown';
  const acks = listener.relays.filter(r => r.state === 'subscribed' && r.replies).map(r =>
    el('div', 'ops-acks', el('strong', '', r.url), el('dl', '',
      ...replies.map(key => el('div', '', el('dt', '', name(key)), el('dd', '', number(r.replies[key])))))));
  return card('NWC relays', badge(listener.health),
    el('p', 'ops-summary', el('strong', '', number(listener.subscribed)),
      ` subscribed · ${number(listener.required)} required · ${number(listener.configured)} configured`),
    ...(rows.length ? rows : [el('p', '', 'No relay data available.')]),
    line('Wallet issuance', gate[wallet.gate] || 'Unknown'), line('Spending', spending),
    fold('NIP-47 reply acknowledgements',
      ...(acks.length ? acks : ['No active subscription has reply counts.']),
      el('p', 'ops-note', 'Counts reset on reconnection. Each relay counts its own copy of a reply.')),
    el('p', 'ops-note', 'Client delivery is unverified. Relay acceptance cannot prove that the wallet received a reply.'));
}

function priceCard(price) {
  const attempts = price.history.map(h => line(stamp(h.finished_ms), badge(h.outcome)));
  const failed = price.history[0]?.outcome === 'failure' && !price.refreshing;
  return card('Execution pricing', badge(price.status),
    el('p', 'ops-summary', el('strong', '', duration(price.price_age_ms)), ' since the last update'),
    failed ? el('p', 'ops-warning', 'The latest refresh failed. ' +
      (price.status === 'fresh' ? 'The previous price is still within the age limit.' : 'A fresh price is unavailable.')) : '',
    line('Feed updated', stamp(price.price_updated_ms)),
    line('Last attempt', price.refreshing ? 'In progress' : stamp(price.last_attempt_ms)),
    line('Last failure', price.last_failure_ms == null ? 'None recorded' : stamp(price.last_failure_ms)),
    line('Refresh interval', duration(price.interval_ms)), line('Maximum price age', duration(price.max_age_ms)),
    fold(`Refresh history (${attempts.length})`, ...attempts),
    el('p', 'ops-note', 'The refresh timer starts when the previous attempt finishes.'));
}

function counters(metrics, history) {
  const picker = el('select', '', new Option('Cumulative totals', ''));
  picker.setAttribute('aria-label', 'Compare L402 counts with a retained sample');
  history.forEach((sample, i) => {
    if (sample.metrics?.available && stamp(sample.observed_at_ms) !== '—') {
      picker.add(new Option('Since ' + stamp(sample.observed_at_ms), String(i)));
    }
  });
  const body = el('div');
  const draw = () => {
    const base = history[picker.value]?.metrics;
    const value = (path) => {
      const get = obj => path.split('.').reduce((v, key) => v?.[key], obj);
      const now = get(metrics), before = get(base);
      if (!base || number(now) === '—') return number(now);
      if (number(before) === '—') return '—';
      return now < before ? 'Reset' : number(now - before);
    };
    const totals = el('dl', 'ops-totals');
    for (const [key, label] of Object.entries({
      challenges: 'Challenges', payments: 'Payments', received_msat: 'Received (msat)', redemptions: 'Redemptions'
    })) {
      totals.append(el('div', '', el('dt', '', label), el('dd', '', value(key))));
    }
    const table = el('table');
    table.setAttribute('aria-label', 'L402 challenges and HTTP responses by route group');
    const header = table.createTHead().insertRow();
    for (const label of ['Route', 'Challenges', 'HTTP 402', 'HTTP 200', 'HTTP 400', 'HTTP 503']) {
      const short = label.replace('HTTP ', '').replace('Challenges', 'Issued');
      const th = el('th', '', el('span', 'ops-full', label), el('span', 'ops-short', short));
      th.setAttribute('aria-label', label);
      header.append(th);
    }
    const rows = table.createTBody();
    for (const [route, title] of Object.entries(routes)) {
      const row = rows.insertRow();
      row.append(el('th', '', title));
      for (const key of ['challenges', 'http_402', 'http_200', 'http_400', 'http_503']) {
        row.insertCell().textContent = value(`routes.${route}.${key}`);
      }
    }
    const scroll = el('div', 'ops-scroll', table);
    scroll.tabIndex = 0;
    const runs = ['ok', 'notok', 'error'].map(key => line('Run · ' + key, value('runs.' + key)));
    const steps = ['success', 'fail', 'error', 'notfound'].map(key => line('Step · ' + key, value('steps.' + key)));
    body.replaceChildren(totals, scroll, fold('Execution outcomes', ...runs, ...steps));
  };
  picker.addEventListener('change', draw);
  draw();
  return card('L402 activity', picker,
    metrics.available ? '' : el('p', 'ops-warning', 'Some counters are unavailable.'),
    body, el('p', 'ops-note', 'Issued challenges cover every route. HTTP 200 includes account requests. A dash means missing data. A reset prevents comparison.'));
}

function render(data) {
  const {release, history, references} = data;
  const historyRows = history.slice(0, 6).map(s =>
    line(stamp(s.observed_at_ms), `${name(s.health)} · ${number(s.subscribed)} subscribed`));
  const ids = Object.entries(refs).filter(([key]) => references[key])
    .map(([key, title]) => line(title, el('code', '', references[key])));
  return [
    el('div', 'ops-grid', relayCard(data.listener, data.wallet), priceCard(data.price)),
    counters(data.metrics, history),
    el('section', 'workspace-card',
      el('h2', '', 'Snapshot details'),
      el('p', 'ops-note', `${history.length} of ${number(data.history_limit)} samples in memory · ${duration(data.history_interval_ms)} interval. Review the downloaded history before sharing.`),
      fold('Recent relay samples', ...historyRows, historyRows.length ? '' : 'No retained samples.'),
      fold('Node and registry references', line('Revision', el('code', '', release.git_sha || '—')),
        line('Instance', el('code', '', data.instance || '—')),
        line('Wallet methods', data.wallet.methods?.join(', ') || '—'), ...ids,
        el('p', 'ops-note', 'References come from the node configuration. Verify them against the chain.')))
  ];
}

function mount(panel) {
  const status = panel.querySelector('#ops-status');
  const observations = panel.querySelector('#ops-observations');
  const refresh = panel.querySelector('#ops-refresh');
  const download = panel.querySelector('#ops-download');
  let pending, snapshot;

  function clear() {
    pending?.abort();
    pending = snapshot = null;
    observations.replaceChildren();
    status.textContent = '';
    status.removeAttribute('data-tone');
    refresh.disabled = false;
    download.disabled = true;
  }

  async function load() {
    if (panel.hidden || pending) return;
    clear();
    const request = pending = new AbortController();
    const timeout = setTimeout(() => request.abort(), 15000);
    refresh.disabled = true;
    status.textContent = 'Reading the node snapshot…';
    try {
      const response = await fetch('/api/node_admin/operations', {
        method: 'GET', mode: 'same-origin', credentials: 'same-origin', redirect: 'error', cache: 'no-store',
        headers: {accept: 'application/json'}, signal: request.signal
      });
      if (!response.ok) throw new Error();
      const data = await response.json();
      if (pending !== request || panel.hidden) return;
      if (data.schema !== 1 || stamp(data.observed_at_ms) === '—') throw new Error();
      observations.replaceChildren(...render(data));
      status.textContent = [stamp(data.observed_at_ms), data.release.version, data.release.build_env,
        data.release.git_sha?.slice(0, 12), data.release.runtime_modified && 'Runtime modified'].filter(Boolean).join('  ·  ');
      snapshot = data;
      download.disabled = false;
    } catch {
      if (pending !== request) return;
      clear();
      status.dataset.tone = 'error';
      status.textContent = 'Snapshot unavailable. Check your node admin session and refresh.';
    } finally {
      clearTimeout(timeout);
      if (pending === request) {
        pending = null;
        refresh.disabled = false;
      }
    }
  }

  download.addEventListener('click', () => {
    if (!snapshot || panel.hidden) return;
    const file = new Blob([JSON.stringify(snapshot, fields, 2)], {type: 'application/json'});
    const link = document.createElement('a');
    link.href = URL.createObjectURL(file);
    link.download = `node-operations-${snapshot.observed_at_ms}.json`;
    link.click();
    setTimeout(() => URL.revokeObjectURL(link.href), 1000);
  });
  refresh.addEventListener('click', load);
  document.addEventListener('damage:panelchange', () => panel.hidden ? clear() : load());
  document.addEventListener('auth:changed', event => {
    clear();
    if (event.detail?.authenticated) load();
  });
  window.addEventListener('pagehide', clear);
  window.addEventListener('pageshow', event => { if (event.persisted) load(); });
  load();
}

const panel = document.getElementById('node-operations-tab');
if (panel) mount(panel);
