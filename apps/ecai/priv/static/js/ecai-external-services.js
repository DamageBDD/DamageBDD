/* Node-admin configuration only. Keys are never loaded back, cached, or written
 * to browser storage. Server-side authorization is independent of these UI hints. */
export function initExternalServices({request, canManage}) {
  const $ = id => document.getElementById(id);
  const root = $('externalServices');
  if (!root) return {refresh() {}, reset() {}, accessChanged() {}, setVisible() {}};
  const path = '/ecai/admin/external-services';
  let visible = false, data = null, revision = null, dirty = false, busy = false, epoch = 0, controller = null;
  const text = (id, value) => {$(id).textContent = String(value ?? '—');};
  const notice = (message, error = false) => {text('eesNotice', message); $('eesNotice').dataset.error = String(error);};
  const messages = {
    stale_revision: 'Another administrator changed these settings. Your non-secret edits are preserved. Reload saved settings before trying again.',
    credential_store_unavailable: 'The encrypted DamageBDD vault is unavailable. The settings were not applied. Unlock or repair the vault before saving a new secret.',
    persistence_failed: 'The settings file could not be saved. The active configuration was not changed.',
    credential_identity_changed: 'A different client ID or authentication mode requires replacing or explicitly unlinking the saved secret.',
    credentials_required: 'Enter a client ID and store a secret before enabling licensed OAuth2 observations.',
    invalid_poll_interval: 'Use 120–86,400 seconds for OAuth2 or 900–86,400 seconds for anonymous access.',
    invalid_public_origin: 'Enter only an HTTP(S) origin, with no path, query or trailing slash.',
    anonymous_credentials_forbidden: 'Anonymous mode requires an empty client ID and an explicitly unlinked saved secret.',
    external_services_admin_disabled: 'External-service administration is disabled by this node’s deployment configuration.'
  };
  const errorMessage = error => messages[error?.body?.error] || ([401,403].includes(error?.status)
    ? 'A managed, server-authorized node-administrator session is required.'
    : 'The request could not be confirmed. Refresh status before retrying; a save may already have completed.');
  const unpack = response => {
    const next = response?.external_services;
    if (response?.ok !== true || !Number.isInteger(next?.revision) || !next?.config?.opensky || !next?.config?.flight_demo)
      throw new Error('invalid_response');
    return next;
  };
  const utc = seconds => Number.isInteger(seconds) ? new Date(seconds * 1000).toISOString().replace('T', ' ').replace('.000Z', ' UTC') : '—';
  const human = value => typeof value === 'string' ? value.replaceAll('_', ' ') : '—';
  function wipeSecret() { $('eesSecret').value = ''; if ($('eesSecretAction').value === 'replace') $('eesSecretAction').value = 'keep'; }
  function controls() {
    const allowed = visible && canManage() && data !== null && !busy;
    const anonymous = $('eesAuth').value === 'anonymous';
    $('eesFields').disabled = !allowed;
    $('eesSecret').disabled = !allowed || anonymous || $('eesSecretAction').value !== 'replace';
    $('eesClientId').disabled = !allowed || anonymous;
    $('eesSecretAction').querySelector('[value="replace"]').disabled = anonymous;
    $('eesSave').disabled = !allowed || !dirty;
    $('eesReload').disabled = !visible || !canManage() || busy;
    $('eesRefresh').disabled = !visible || !canManage() || busy;
    $('eesPoll').min = anonymous ? '900' : '120';
    text('eesPollHelp', `${anonymous ? 'Anonymous: 900' : 'OAuth2: 120'}–86,400 seconds. Provider quotas still apply.`);
    text('eesSecretHelp', $('eesSecretAction').value === 'replace' ? 'Write-only. Cleared after the save attempt or when you leave this page.'
      : $('eesSecretAction').value === 'clear' ? 'Unlinks the credential on save. Existing vault records are retained; revoke unused keys with the provider.'
      : 'The saved secret is retained; it is never inserted into this form.');
    text('eesDraft', data ? (dirty ? `Unsaved edits · based on r${revision}` : `Saved · r${revision}`) : 'No configuration loaded');
  }
  function renderSnapshot() {
    text('eesRevision', `Revision ${data.revision}`);
    text('eesSource', data.source === 'deployment' ? 'ECAI application configuration' : 'Persisted dashboard configuration');
    text('eesCredential', data.credential_configured ? 'Configured' : 'Not configured');
    const runtime = data.runtime;
    text('eesRuntime', runtime ? human(runtime.state) : 'Applying');
    text('eesRuntimeDetail', runtime?.configuration_applied ? `Adapter has configuration r${runtime.applied_revision}` : 'Refresh status to confirm activation');
    text('eesApplied', runtime ? (runtime.configuration_applied ? `Yes · r${runtime.applied_revision}` : 'Pending') : 'Pending');
    text('eesSnapshot', utc(runtime?.snapshot_time)); text('eesNext', utc(runtime?.next_poll_at));
    text('eesError', runtime?.error ? human(runtime.error) : runtime ? 'No error reported' : 'Awaiting status');
  }
  function fill() {
    const o = data.config.opensky;
    revision = data.revision;
    $('eesEnabled').checked = o.enabled === true; $('eesPermission').checked = o.license_confirmed === true;
    $('eesAuth').value = o.auth_mode; $('eesPoll').value = String(o.poll_seconds);
    $('eesClientId').value = o.client_id; $('eesOrigin').value = data.config.flight_demo.public_origin;
    $('eesSecretAction').value = 'keep'; wipeSecret(); dirty = false; controls();
  }
  async function refresh(discard = false) {
    if (!visible || busy) return;
    if (!canManage()) {reset(); notice('A node-administrator session is required.'); return;}
    const ticket = epoch; busy = true; controller = new AbortController(); controls();
    try {
      const next = unpack(await request(path, {signal: controller.signal}));
      if (ticket !== epoch || !visible || !canManage()) return;
      data = next; renderSnapshot();
      if (!dirty || discard) fill();
      notice(dirty ? `Status refreshed at saved revision ${data.revision}. Your draft is still based on revision ${revision}.` : 'Configuration loaded. Secret values are never returned to the browser.');
    } catch (error) {if (ticket === epoch) notice(errorMessage(error), true);}
    finally {if (ticket === epoch) {busy = false; controller = null; controls();}}
  }
  async function save(event) {
    event.preventDefault();
    if (!visible || !canManage() || !data || busy || !dirty || !$('eesForm').reportValidity()) return;
    const action = $('eesSecretAction').value;
    if (action === 'replace' && !$('eesSecret').value) {notice('Enter a new secret, or choose Keep saved credential.', true); return;}
    if (action === 'clear' && !window.confirm('Unlink this node’s saved OpenSky credential? This does not revoke the provider key or erase historical vault entries.')) return;
    const body = {revision, secret_action: action, config: {
      opensky: {enabled: $('eesEnabled').checked, license_confirmed: $('eesPermission').checked,
        auth_mode: $('eesAuth').value, client_id: $('eesClientId').value.trim(), poll_seconds: Number($('eesPoll').value)},
      flight_demo: {public_origin: $('eesOrigin').value.trim()}
    }};
    if (action === 'replace') body.client_secret = $('eesSecret').value;
    const ticket = epoch; busy = true; controller = new AbortController(); controls();
    try {
      const response = await request(path, {method: 'POST', body, signal: controller.signal});
      if (ticket !== epoch || !visible || !canManage()) return;
      data = unpack(response); fill(); renderSnapshot();
      notice('Saved. The adapter reloads this configuration and clears old tokens and observations. Its next fetch respects the existing cooldown.');
    } catch (error) {if (ticket === epoch) notice(errorMessage(error), true);}
    finally {
      delete body.client_secret;
      if (ticket === epoch) {wipeSecret(); busy = false; controller = null; controls();}
    }
  }
  $('eesForm').addEventListener('submit', save);
  $('eesFields').addEventListener('input', () => {if (data && canManage() && !busy) {dirty = true; controls();}});
  $('eesFields').addEventListener('change', () => {if (data && canManage() && !busy) {dirty = true; controls();}});
  $('eesAuth').addEventListener('change', () => {
    if ($('eesAuth').value === 'anonymous') {
      $('eesClientId').value = ''; $('eesSecret').value = ''; $('eesSecretAction').value = 'clear';
      $('eesPoll').value = String(Math.max(900, Number($('eesPoll').value) || 900));
    }
    controls();
  });
  $('eesSecretAction').addEventListener('change', () => {if ($('eesSecretAction').value !== 'replace') $('eesSecret').value = ''; controls();});
  $('eesRefresh').addEventListener('click', () => refresh());
  $('eesReload').addEventListener('click', () => {if (!dirty || window.confirm('Discard this draft and reload the saved configuration?')) {wipeSecret(); refresh(true);}});
  function reset() {
    epoch++; controller?.abort(); controller = null; wipeSecret();
    data = null; revision = null; dirty = false; busy = false;
    $('eesForm').reset();
    for (const id of ['eesRevision','eesSource','eesCredential','eesRuntime','eesRuntimeDetail','eesApplied','eesSnapshot','eesNext','eesError']) text(id, 'Not loaded');
    controls();
  }
  document.addEventListener('ecai:identity-changed', reset);
  window.addEventListener('pagehide', reset);
  controls();
  return {refresh, reset,
    accessChanged() {if (!canManage()) {reset(); notice('A node-administrator session is required.');} else controls();},
    setVisible(value) {visible = Boolean(value); if (!visible) reset(); else controls();}
  };
}
