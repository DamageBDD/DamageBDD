import {connection, serverURL, topicList, accountTopics} from './ntfy-model.js';
const $ = id => document.getElementById(id);
let snapshot = null, busy = false, setup = null, secretTimer;
function notice(text, kind = 'info') { $('notice').textContent = text; $('notice').dataset.kind = kind; $('notice').hidden = false; }
function clearToken() { clearTimeout(secretTimer); $('device-token').value = ''; $('device-token').type = 'password'; $('show-token').textContent = 'Show token'; $('secret-panel').hidden = true; }
function lock(value) {
  busy = value;
  $('config-fields').disabled = value || !snapshot;
  $('device-fields').disabled = value || !snapshot;
  $('refresh').disabled = value;
  $('qr-topic').disabled = value || !setup;
  $('send-test').disabled = value || !snapshot?.runtime?.ready || !setup || snapshot.pending_apply;
  for (const b of $('devices').querySelectorAll('button')) b.disabled = value;
}
async function request(payload) {
  const opts = {method: payload ? 'POST' : 'GET', credentials: 'same-origin', cache: 'no-store', headers: {Accept: 'application/json'}};
  if (payload) {
    opts.headers['Content-Type'] = 'application/json'; opts.headers['X-Damage-Settings-Action'] = '1';
    opts.body = JSON.stringify({...payload, version: snapshot?.version});
  }
  const response = await fetch('/api/admin/ntfy', opts);
  let data; try { data = await response.json(); } catch { throw new Error(`HTTP ${response.status}: invalid server response`); }
  if (!response.ok) throw new Error(response.status === 409 ? 'Settings changed elsewhere. Refresh before trying again.' : (data.error || `HTTP ${response.status}`));
  return data;
}
async function run(fn) {
  if (busy) return;
  lock(true);
  try { await fn(); } catch (e) { notice(e.message, 'error'); } finally { lock(false); }
}
function renderQR() {
  setup = null; $('connection-qr').replaceChildren(); $('qr-panel').hidden = true; $('qr-empty').hidden = false;
  try {
    const base = snapshot?.effective_public_url ?? snapshot?.values?.public_url, topic = $('qr-topic').value;
    if (!base || !topic) return;
    setup = connection(base, topic);
    $('connection-server').value = setup.server; $('connection-topic-url').value = setup.topicURL;
    $('setup-link').href = setup.setupURL;
    if (typeof window.QRCode !== 'function') throw new Error('QR renderer unavailable. Use the setup link below.');
    new window.QRCode($('connection-qr'), {text: setup.setupURL, width: 256, height: 256,
      colorDark: '#000000', colorLight: '#ffffff', correctLevel: window.QRCode.CorrectLevel.M});
    $('qr-panel').hidden = false; $('qr-empty').hidden = true;
  } catch (e) {
    if (setup) $('qr-panel').hidden = false;
    $('qr-empty').textContent = e.message;
  }
}
function deviceList() {
  $('devices').replaceChildren();
  for (const d of snapshot.devices || []) {
    const row = document.createElement('div'); row.className = 'ntfy-device';
    const info = document.createElement('div'), name = document.createElement('strong'), scope = document.createElement('p'), expiry = document.createElement('p');
    name.textContent = d.subject;
    scope.textContent = `Read: ${d.read.join(', ') || 'none'} · Write: ${d.write.join(', ') || 'none'}`;
    expiry.textContent = d.expires ? `Expires ${new Date(d.expires * 1000).toLocaleString()}` : 'No expiry';
    info.append(name, scope, expiry);
    const revoke = document.createElement('button'); revoke.type = 'button'; revoke.className = 'settings-secondary'; revoke.textContent = 'Revoke';
    revoke.addEventListener('click', () => {
      if (!confirm(`Revoke notification access for ${d.subject}?`)) return;
      run(async () => { clearToken(); const r = await request({action: 'revoke_device', id: d.id}); await refresh(); resultNotice(r, 'Device revoked.'); });
    });
    row.append(info, revoke); $('devices').append(row);
  }
  if (!snapshot.devices?.length) $('devices').textContent = 'No device credentials yet.';
}
async function refresh() {
  snapshot = await request(); const v = snapshot.values;
  for (const input of document.querySelectorAll('[data-key]')) {
    const value = v[input.dataset.key];
    if (input.type === 'checkbox') input.checked = value === true; else input.value = value ?? '';
  }
  $('public-url').placeholder = snapshot.default_public_url || 'Node API URL unavailable';
  $('account-topics').value = (v.account_topics || []).map(r => `${r.account} = ${r.topic}`).join('\n');
  $('service-state').textContent = snapshot.pending_apply ? 'Saved changes pending apply' : snapshot.runtime?.ready ? 'Running' : snapshot.runtime?.enabled ? 'Unavailable' : 'Disabled';
  $('subscriber-count').textContent = snapshot.runtime?.subscribers ?? 0;
  $('message-count').textContent = snapshot.runtime?.messages ?? 0;
  $('config-path').textContent = snapshot.config_file; $('config-preview').textContent = snapshot.config_preview;
  $('probe-note').textContent = `${snapshot.operator_probe_count} operator-configured health probe(s). Existing health-result hooks remain unchanged; this page does not create a second LLM registry.`;
  const previous = $('qr-topic').value;
  const topics = [...new Set([v.system_topic,v.llm_topic,...(v.account_topics || []).map(x => x.topic),...(snapshot.devices || []).flatMap(d => d.read)])];
  $('qr-topic').replaceChildren(...topics.map(t => {const o = document.createElement('option'); o.value = t; o.textContent = t; return o;}));
  if (topics.includes(previous)) $('qr-topic').value = previous;
  if (!$('device-read').value) $('device-read').value = `${v.system_topic}, ${v.llm_topic}`;
  renderQR(); deviceList();
}
function resultNotice(r, success) {
  if (r.applied === false) notice(`Saved, but activation needs attention (${r.apply_error || 'apply failed'}). Check the runtime state and configuration, then apply saved settings.`, 'error');
  else notice(success);
}
$('refresh').addEventListener('click', () => run(async () => {clearToken(); await refresh(); notice('Configuration refreshed.');}));
$('qr-topic').addEventListener('change', () => {renderQR(); lock(false);});
$('config-form').addEventListener('submit', e => { e.preventDefault(); run(async () => {
  clearToken(); const changes = {};
  for (const input of document.querySelectorAll('[data-key]')) {
    const k = input.dataset.key;
    let value = input.type === 'checkbox' ? input.checked : input.type === 'number' ? Number(input.value) : input.value.trim();
    if (input.type === 'number' && (!Number.isSafeInteger(value) || value < Number(input.min) || value > Number(input.max))) throw new Error(`Invalid value for ${k}.`);
    if (k === 'public_url' && value) value = serverURL(value).href;
    if (value !== snapshot.values[k]) changes[k] = value;
  }
  const mappings = accountTopics($('account-topics').value);
  if (JSON.stringify(mappings) !== JSON.stringify(snapshot.values.account_topics)) changes.account_topics = mappings;
  const r = await request({action: 'save', changes}); await refresh(); resultNotice(r, 'Saved and applied. Notification subscribers will reconnect.');
});});
$('apply').addEventListener('click', () => run(async () => {clearToken(); const r = await request({action: 'apply'}); await refresh(); resultNotice(r,'Saved notification settings applied.');}));
$('device-form').addEventListener('submit', e => {e.preventDefault(); run(async () => {
  clearToken(); const days = Number($('device-days').value);
  const r = await request({action: 'create_device', subject: $('device-label').value.trim(),
    read: topicList($('device-read').value, false), write: topicList($('device-write').value),
    expires: days ? Math.floor(Date.now()/1000) + days*86400 : 0});
  // Display before refreshing: a transient refresh failure must not lose a
  // successfully persisted token's only plaintext delivery.
  if (r.device_token) { $('device-token').value = r.device_token; $('secret-panel').hidden = false; secretTimer = setTimeout(clearToken,300000); }
  await refresh(); resultNotice(r,'Device credential created. Copy its token now.');
});});
$('clear-token').addEventListener('click',clearToken);
$('show-token').addEventListener('click',() => {const hidden = $('device-token').type === 'password'; $('device-token').type = hidden ? 'text' : 'password'; $('show-token').textContent = hidden ? 'Hide token' : 'Show token';});
async function copy(value,input) {
  try {await navigator.clipboard.writeText(value); notice('Copied.');}
  catch {input?.focus(); input?.select(); notice('Clipboard unavailable. Select and copy the displayed value.');}
}
$('copy-token').addEventListener('click',() => copy($('device-token').value,$('device-token')));
$('copy-link').addEventListener('click',() => {if(setup) copy(setup.setupURL);});
$('send-test').addEventListener('click',() => run(async () => {await request({action:'test',topic:$('qr-topic').value}); notice('Test published. Check the selected topic on your phone.');}));
window.addEventListener('pagehide',clearToken);
window.addEventListener('load',() => {if (snapshot) renderQR();});
run(refresh);
