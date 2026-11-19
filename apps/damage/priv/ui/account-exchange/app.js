const $ = id => document.getElementById(id);
const API = '/api/account/exchanges/coinstore';
const state = { busy: false, ready: false, owner: null, data: null, rotating: false };
const secure = window.isSecureContext && location.protocol === 'https:';
const messages = {
  account_sign_in_required: 'Sign in to DamageBDD first. A Coinstore key does not replace account authentication.',
  disabled_or_not_writer: 'Account connection storage is not enabled on this node, or this is not its designated writer. Ask the operator to configure it; no credentials have been saved.',
  inventory_unavailable: 'The encrypted account connection store is unavailable. Do not reset its files or keys.',
  account_connection_unavailable: 'The account connection service is unavailable. Status is unknown, not disconnected.',
  exchange_account_change_forbidden: 'These keys belong to a different exchange account. The saved exchange UID cannot be silently changed.',
  connection_already_owned: 'This exchange identity is already bound to another DamageBDD account.',
  unresolved_action: 'An account action is unresolved. Reconcile it before changing or disconnecting keys.',
  exchange_rejected: 'Coinstore rejected the verification request. Check the key pair, allowed outgoing IP and read permissions.',
  account_session_changed_or_origin_denied: 'Your account session changed or the origin check failed. Refresh status before trying again.',
  execution_state_unknown: 'The result is uncertain. Refresh connection status before retrying; saving may have completed.',
  invalid_key_or_secret: 'Enter both keys exactly as issued, without whitespace or control characters.'
};
function notice(message, tone = 'info') { $('notice').textContent = message; $('notice').dataset.tone = tone; }
function clearSecrets() { $('api-key').value = ''; $('api-secret').value = ''; $('permissions').checked = false; }
function controls() {
  const available = state.ready && !state.busy && secure;
  $('connection-fields').disabled = !available;
  ['rotate', 'disconnect'].forEach(id => { $(id).disabled = !available; });
  ['refresh', 'retry'].forEach(id => { $(id).disabled = state.busy; });
}
function unavailable(error) {
  state.ready = false; state.owner = null; state.data = null; state.rotating = false;
  clearSecrets(); $('connect-form').hidden = true; $('connected-actions').hidden = true;
  $('signin').hidden = error.code !== 'account_sign_in_required';
  $('service-help').hidden = error.code === 'account_sign_in_required';
  $('connection-state').textContent = 'Unavailable'; $('connection-state').dataset.connected = 'false';
  $('owner').textContent = '—'; $('exchange-uid').textContent = '—'; $('automation').textContent = 'Not changed';
  $('connection-copy').textContent = 'Connection status could not be verified. No saved credentials are shown.';
  notice(error.message, 'error'); controls();
}
function render(data) {
  if (!data || data.scope !== 'account_connection' || typeof data.owner !== 'string' ||
      !data.owner.startsWith('ak_') || typeof data.connected !== 'boolean') {
    throw new Error('Invalid account connection response. No credentials can be submitted.');
  }
  if (state.owner && state.owner !== data.owner) clearSecrets();
  state.data = data; state.owner = data.owner; state.ready = true;
  $('signin').hidden = true; $('service-help').hidden = true;
  $('owner').textContent = data.owner;
  $('exchange-uid').textContent = data.exchange_uid || 'Verified when you connect';
  $('automation').textContent = data.paused ? 'Paused' : `${data.policy_mode || 'Unknown'} · existing policy`;
  $('connection-state').textContent = data.connected ? 'Connected' : 'Not connected';
  $('connection-state').dataset.connected = String(data.connected);
  $('connection-copy').textContent = data.connected
    ? 'A credential is saved for this account. Status does not revalidate Coinstore access or verify API permission settings.'
    : 'No Coinstore credential is saved for this account. Verify and save a key below.';
  $('connected-actions').hidden = !data.connected;
  $('connect-form').hidden = data.connected && !state.rotating;
  $('cancel-rotation').hidden = !data.connected;
  $('connect').textContent = data.connected ? 'Verify replacement keys & keep paused' : 'Verify & save for my account';
  controls();
}
async function api(action, body) {
  const ctl = new AbortController();
  const timeout = setTimeout(() => ctl.abort(), body === undefined ? 20000 : 190000);
  try {
    const headers = { Accept: 'application/json' };
    if (body !== undefined) Object.assign(headers, {
      'Content-Type': 'application/json', 'X-Damage-Settings-Action': '1',
      'X-Damage-Account-Owner': state.owner
    });
    const r = await fetch(`${API}/${action}`, { method: body === undefined ? 'GET' : 'POST',
      headers, credentials: 'same-origin', cache: 'no-store', redirect: 'error',
      ...(body === undefined ? {} : { body: JSON.stringify(body) }), signal: ctl.signal });
    if (!/^application\/json(?:\s*;|$)/i.test(r.headers.get('content-type') || '')) {
      throw new Error(`HTTP ${r.status}: expected JSON. Check route deployment and sign-in.`);
    }
    const result = await r.json();
    if (!r.ok || result?.ok !== true) {
      const code = typeof result?.error === 'string' ? result.error : 'account_connection_unavailable';
      const error = new Error(messages[code] || `Connection request failed (${code}).`);
      error.code = code; throw error;
    }
    return result.data;
  } catch (e) {
    if (e.name === 'AbortError') throw new Error('Connection request timed out. Refresh status before retrying; no automatic retry is performed.');
    throw e;
  } finally { clearTimeout(timeout); }
}
async function refresh() {
  if (state.busy) return;
  state.busy = true; controls();
  try {
    const data = await api('status'); render(data);
    notice(secure ? 'Account connection status loaded. This page does not place orders or spend node funds.'
                  : 'Use HTTPS before entering exchange credentials. Connection changes are disabled.', secure ? 'info' : 'error');
  } catch (e) { unavailable(e); }
  finally { state.busy = false; controls(); }
}
async function mutate(action, fields) {
  if (state.busy || !state.ready || !secure) return;
  state.busy = true; controls(); notice(action === 'connect' ? 'Verifying exchange identity and saving encrypted account credentials…' : 'Disconnecting this account credential…');
  try {
    const data = await api(action, fields); state.rotating = false; clearSecrets(); render(data);
    notice(action === 'connect' ? 'Connection saved. Account automation is paused; node credentials and live makers were not changed.'
                                : 'Saved credential removed. Revoke the key at Coinstore to disable it there. Account automation stays paused.', 'good');
  } catch (e) { unavailable(e); }
  finally { state.busy = false; clearSecrets(); controls(); }
}
$('connect-form').addEventListener('submit', async e => {
  e.preventDefault();
  if (!state.ready || state.busy || !secure) return;
  const key = $('api-key').value, secret = $('api-secret').value;
  if (!key || !secret || /[\x00-\x20\x7f]/.test(key + secret) || !$('permissions').checked) {
    notice('Enter both keys without whitespace and acknowledge the permission requirements.', 'error'); return;
  }
  const fields = { api_key: key, api_secret: secret, permissions_acknowledged: true };
  clearSecrets(); await mutate('connect', fields);
});
$('rotate').addEventListener('click', () => { state.rotating = true; render(state.data); $('api-key').focus(); });
$('cancel-rotation').addEventListener('click', () => { state.rotating = false; clearSecrets(); render(state.data); });
$('disconnect').addEventListener('click', () => {
  if (confirm('Remove this account’s saved Coinstore credential and keep its automation paused? This does not revoke the key at Coinstore.')) mutate('disconnect', {});
});
for (const id of ['refresh', 'retry']) $(id).addEventListener('click', refresh);
window.addEventListener('pagehide', clearSecrets);
refresh();
