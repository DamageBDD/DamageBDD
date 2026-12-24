/* Account compute settings. Provider credentials are write-only. */
(() => {
  'use strict';
  const $ = id => document.getElementById(id);
  const endpoint = '/ecai/compute/connectors';
  const fields = ['id', 'provider', 'model', 'enabled', 'host', 'port', 'transport', 'max_output_tokens'];
  const names = {openai: 'OpenAI', anthropic: 'Claude / Anthropic', gemini: 'Google Gemini', ollama: 'Ollama'};
  const defaults = {
    openai: {host: 'api.openai.com', port: 443, transport: 'tls'},
    anthropic: {host: 'api.anthropic.com', port: 443, transport: 'tls'},
    gemini: {host: 'generativelanguage.googleapis.com', port: 443, transport: 'tls'},
    ollama: {host: 'ollama.com', port: 443, transport: 'tls'}
  };
  let request, toast, openLogin, currentToken, ready = false, snapshot = null;
  let epoch = 0, busy = false, editorId = null, editorOriginal = null;
  let catalogEpoch = 0, catalogBusy = false, catalog = null;
  const testResults = new Map();
  const label = (id, text) => { if ($(id)) $(id).textContent = text; };
  const own = c => Object.fromEntries(fields.filter(k => c[k] !== undefined).map(k => [k, c[k]]));
  const selectedValue = () => snapshot?.mode === 'account' ? `account:${snapshot.selected_connector}` : 'node';
  const connectorName = c => `${names[c.provider] || c.provider} · ${c.model}`;
  function message(error) {
    const tag = error?.body?.error || error?.message || 'Compute settings request failed';
    const friendly = {
      stale_revision: 'Settings changed elsewhere. Refresh and try again.',
      account_credential_unavailable: 'The saved API key is unavailable. Check the node vault or replace the key.',
      credential_required: 'Enter an API key to fetch models and save this provider.',
      credential_destination_changed: 'Enter a new API key for the changed provider or endpoint.',
      account_endpoint_not_allowed: 'This endpoint needs approval from the node operator.',
      connection_test_rate_limited: 'Please wait a moment before testing again.',
      provider_rate_limited: 'The provider is rate limiting requests. Try again shortly.',
      connection_auth_failed: 'The provider rejected this request. Check the API key and its permissions.',
      connection_timeout: 'The provider did not respond in time. Try again shortly.',
      connection_unreachable: 'The provider could not be reached. Check the approved endpoint and network.',
      connection_catalog_incomplete: 'The provider model list could not be fully checked. Try again or check the model in your provider account.',
      account_compute_busy: 'Compute is busy. Wait for active requests to finish, then try again.'
    };
    return friendly[tag] || String(tag).replaceAll('_', ' ');
  }
  function damagePrice(billing) {
    const amount = billing?.price_units, decimals = billing?.decimals;
    if (!Number.isSafeInteger(amount) || amount < 0 || !Number.isInteger(decimals) || decimals < 0 || decimals > 18)
      return 'Price unavailable';
    const scale = 10n ** BigInt(decimals), n = BigInt(amount);
    const fraction = decimals ? String(n % scale).padStart(decimals, '0').replace(/0+$/, '') : '';
    return `${n / scale}${fraction ? `.${fraction}` : ''} DAMAGE / request`;
  }
  function extract(response) {
    if (response?.ok !== true) throw {body: response};
    if (!response.data || !Array.isArray(response.data.connectors)) throw new Error('Unexpected account compute response');
    return response.data;
  }
  function authenticated() {
    if (currentToken?.()) return true;
    openLogin?.('Sign in to manage compute providers.'); return false;
  }
  function isCurrent(generation, token) {
    if (generation !== epoch) return false;
    if (token !== currentToken?.()) { clear(); return false; }
    return true;
  }
  function draft() {
    return {
      id: editorOriginal.id,
      provider: $('accountComputeProvider').value,
      model: $('accountComputeModel').value,
      enabled: $('accountComputeEnabled').checked,
      host: $('accountComputeHost').value.trim(),
      port: Number($('accountComputePort').value),
      transport: $('accountComputeTransport').value,
      max_output_tokens: Number($('accountComputeOutputTokens').value)
    };
  }
  function dirty() {
    return Boolean(editorOriginal && (!editorId || $('accountComputeApiKey').value ||
      JSON.stringify(own(draft())) !== JSON.stringify(own(editorOriginal))));
  }
  function catalogDescriptor() {
    if (!editorOriginal || !snapshot) return '';
    return JSON.stringify([snapshot.revision, editorOriginal.id,
      $('accountComputeProvider').value, $('accountComputeHost').value.trim(),
      Number($('accountComputePort').value), $('accountComputeTransport').value]);
  }
  function modelOption(text, value = '') {
    const option = document.createElement('option'); option.value = value;
    option.textContent = text; return option;
  }
  function invalidateCatalog(note = 'Fetch models from this provider to choose a model.') {
    catalogEpoch++; catalogBusy = false; catalog = null;
    $('accountComputeModel').replaceChildren(modelOption('Fetch models first'));
    $('accountComputeModel').value = '';
    label('accountComputeCatalogStatus', note);
    label('accountComputeCatalogWarning', '');
    $('accountComputeCatalogWarning').hidden = true;
    updateButtons();
  }
  function modelSelected() {
    return Boolean(catalog && catalog.descriptor === catalogDescriptor() &&
      catalog.models.includes($('accountComputeModel').value));
  }
  function catalogCurrent(generation, settingsGeneration, token) {
    if (generation !== catalogEpoch || settingsGeneration !== epoch || !editorOriginal) return false;
    if (token !== currentToken?.()) { clear(); return false; }
    return true;
  }
  async function fetchModels() {
    if (busy || catalogBusy || !snapshot || !editorOriginal || !authenticated()) return;
    const wantedModel = $('accountComputeModel').value ||
      (catalogDescriptor() === JSON.stringify([snapshot.revision, editorOriginal.id,
        editorOriginal.provider, editorOriginal.host, editorOriginal.port, editorOriginal.transport]) ?
        editorOriginal.model : '');
    invalidateCatalog('Fetching the current model list from your provider…');
    const generation = catalogEpoch, settingsGeneration = epoch, token = currentToken();
    const revision = snapshot.revision, descriptor = catalogDescriptor();
    const connector = {id: editorOriginal.id, provider: $('accountComputeProvider').value,
      host: $('accountComputeHost').value.trim(), port: Number($('accountComputePort').value),
      transport: $('accountComputeTransport').value};
    if ($('accountComputeApiKey').value) connector.api_key = $('accountComputeApiKey').value;
    catalogBusy = true; updateButtons();
    try {
      const response = await request(`${endpoint}/models`, {method: 'POST', body: {revision, connector}});
      if (!catalogCurrent(generation, settingsGeneration, token) || descriptor !== catalogDescriptor()) return;
      if (response?.ok !== true) throw {body: response};
      const result = response.data;
      if (!result || result.id !== connector.id || result.revision !== revision || result.generation_tested !== false ||
          !Array.isArray(result.models) || result.models.length > 4096 ||
          result.models.some(model => typeof model !== 'string' || model.length === 0 || model.length > 256))
        throw new Error('Unexpected model catalogue response');
      // Exact provider IDs only: no aliases, suffix guessing, trimming or fallback.
      const models = [...new Set(result.models)];
      catalog = {descriptor, models};
      const select = $('accountComputeModel');
      select.replaceChildren(modelOption(models.length ? 'Choose a model' : 'No models returned'));
      for (const model of models) select.append(modelOption(model, model));
      select.value = models.includes(wantedModel) ? wantedModel : '';
      label('accountComputeCatalogStatus', models.length ?
        `${models.length} model${models.length === 1 ? '' : 's'} fetched from the provider. Choose the exact model you want to use.` :
        'The provider returned no models. Check your account access or endpoint, then refresh.');
      if (wantedModel && !models.includes(wantedModel)) {
        label('accountComputeCatalogWarning', `Saved or previously selected model “${wantedModel}” is not in the current list. Choose another model before saving.`);
        $('accountComputeCatalogWarning').hidden = false;
      }
    } catch (error) {
      if (!catalogCurrent(generation, settingsGeneration, token)) return;
      catalog = null;
      $('accountComputeModel').replaceChildren(modelOption('Model list unavailable'));
      $('accountComputeModel').value = '';
      label('accountComputeCatalogStatus', `Could not fetch models: ${message(error)}`);
    } finally {
      // Keep the input field for Save, but never keep a credential in a draft or result.
      delete connector.api_key;
      if (catalogCurrent(generation, settingsGeneration, token)) { catalogBusy = false; updateButtons(); }
    }
  }
  function updateButtons() {
    $('accountComputeDefaults').disabled = busy || !snapshot || Boolean(editorOriginal);
    $('accountComputeFields').disabled = busy || !snapshot || !editorOriginal;
    $('accountComputeAdd').disabled = busy || !snapshot || Boolean(editorOriginal) || snapshot.connectors.length >= 16;
    $('accountComputeRefresh').disabled = busy;
    $('accountComputeApplyDefault').disabled = busy || !snapshot || Boolean(editorOriginal) || $('accountComputeDefault').value === selectedValue();
    $('accountComputeSave').disabled = busy || catalogBusy || !snapshot || !editorOriginal || !modelSelected();
    $('accountComputeModel').disabled = busy || catalogBusy || !catalog || catalog.models.length === 0;
    $('accountComputeFetchModels').disabled = busy || catalogBusy || !snapshot || !editorOriginal;
    label('accountComputeFetchModels', catalogBusy ? 'Fetching…' : (catalog || editorId) ? 'Refresh models' : 'Fetch models');
    $('accountComputeCatalog').setAttribute('aria-busy', catalogBusy ? 'true' : 'false');
    $('accountComputeCancel').disabled = busy;
    $('accountComputeRemove').disabled = busy || catalogBusy || !editorId;
    $('accountComputeTestEditor').disabled = busy || catalogBusy || !editorId || dirty();
    $('accountComputeTestEditor').title = dirty() ? 'Save your changes before testing.' : 'Test the saved provider connection.';
    for (const c of snapshot?.connectors || []) {
      for (const action of ['Edit', 'Test', 'Use']) {
        const button = $(`accountCompute${action}-${c.id}`);
        if (button) button.disabled = busy || Boolean(editorOriginal) || (action === 'Use' && !c.enabled);
      }
    }
    if (editorOriginal) {
      const activeDefault = Boolean(editorId && snapshot?.mode === 'account' && snapshot.selected_connector === editorId);
      $('accountComputeUseDefault').disabled = activeDefault;
      if (activeDefault) $('accountComputeUseDefault').checked = true;
      $('accountComputeDefaultHelp').hidden = !activeDefault;
      label('accountComputeSave', $('accountComputeUseDefault').checked ? 'Save & use provider' : 'Save changes');
      label('accountComputeEditorTestHelp', !editorId ? 'Save this provider to test its connection.' :
        dirty() ? 'Save your changes before testing.' : 'Checks provider reachability and the model list. This does not prove API key validity or generation access. No DAMAGE charge.');
    }
  }
  function setBusy(value) { busy = value; updateButtons(); }
  function closeEditor() {
    editorId = null; editorOriginal = null;
    invalidateCatalog();
    $('accountComputeApiKey').value = '';
    $('accountComputeEditor').hidden = true;
    label('accountComputeEditorNotice', '');
    updateButtons();
  }
  function button(id, title, action) {
    const el = document.createElement('button'); el.id = id; el.type = 'button';
    el.className = 'button button-outline button-sm'; el.textContent = title;
    el.addEventListener('click', action); return el;
  }
  function renderProviders() {
    const list = $('accountComputeConnections'); list.replaceChildren();
    const selected = $('accountComputeDefault'); selected.replaceChildren();
    const node = document.createElement('option'); node.value = 'node'; node.textContent = 'Shared node · DAMAGE metered'; selected.append(node);
    for (const c of snapshot?.connectors || []) {
      const active = snapshot.mode === 'account' && snapshot.selected_connector === c.id;
      if (c.enabled) {
        const option = document.createElement('option'); option.value = `account:${c.id}`;
        option.textContent = `${connectorName(c)} · your account`; selected.append(option);
      }
      const card = document.createElement('article'); card.className = 'account-compute-provider';
      const info = document.createElement('div'); info.className = 'account-compute-provider-info';
      const title = document.createElement('strong'); title.textContent = connectorName(c); info.append(title);
      const badges = document.createElement('div'); badges.className = 'account-compute-badges';
      const key = document.createElement('span'); key.id = `accountComputeKey-${c.id}`;
      key.className = `account-compute-badge ${c.has_credential ? 'is-saved' : ''}`;
      key.textContent = c.has_credential ? 'API key saved' : 'No API key saved'; badges.append(key);
      if (active || !c.enabled) {
        const state = document.createElement('span'); state.className = 'account-compute-badge';
        state.textContent = active ? 'Default provider' : 'Disabled'; badges.append(state);
      }
      info.append(badges);
      const result = document.createElement('p'); result.id = `accountComputeTestResult-${c.id}`;
      result.className = 'context-hint account-compute-test-result';
      result.textContent = testResults.get(c.id)?.text || 'Connection not tested in this session.';
      result.dataset.state = testResults.get(c.id)?.state || 'untested';
      result.setAttribute('role', 'status'); info.append(result); card.append(info);
      const actions = document.createElement('div'); actions.className = 'account-compute-provider-actions';
      actions.append(button(`accountComputeTest-${c.id}`, 'Test connection', () => void test(c.id)));
      actions.append(button(`accountComputeEdit-${c.id}`, 'Edit', () => edit(c)));
      if (!active && c.enabled) actions.append(button(`accountComputeUse-${c.id}`, 'Use as default', () => void useDefault(`account:${c.id}`)));
      card.append(actions); list.append(card);
    }
    selected.value = selectedValue();
    $('accountComputeEmpty').hidden = Boolean(snapshot?.connectors.length);
    label('accountComputeRouteHelp', snapshot?.mode === 'account' ?
      'Your provider bills your account directly. If it fails, ECAI will not switch to paid node compute.' :
      'Ready to use with DAMAGE. Connect your own provider below to use its API key instead.');
    updateButtons();
  }
  function render() {
    closeEditor(); renderProviders();
    label('accountComputePrice', damagePrice(snapshot.billing));
    label('accountComputeAvailability', snapshot.billing?.unresolved_count > 0 ?
      'Node compute paused: a payment or request needs operator review.' :
      snapshot.billing?.available === true ? 'Charged before generation, including failed admitted requests.' :
      'Node billing unavailable. Your account providers can still be used.');
    label('accountComputeNotice', 'Your default provider applies to new requests.');
    updateButtons();
  }
  async function refresh({discardDraft = false} = {}) {
    if (!ready || busy || (editorOriginal && dirty() && !discardDraft)) return;
    // Explicit refresh discards the editor and its write-only password.
    closeEditor();
    const generation = ++epoch, token = currentToken?.(); setBusy(true);
    try {
      const result = extract(await request(endpoint));
      if (!isCurrent(generation, token)) return;
      if (result.revision !== snapshot?.revision) testResults.clear();
      snapshot = result; render();
    } catch (error) {
      if (!isCurrent(generation, token)) return;
      snapshot = null; testResults.clear(); renderProviders(); label('accountComputeNotice', message(error));
    } finally { if (isCurrent(generation, token)) setBusy(false); }
  }
  function edit(c) {
    if (busy || !snapshot) return;
    editorId = c?.id || null;
    let id = c?.id;
    if (!id) { let n = 1; while (snapshot.connectors.some(x => x.id === `provider-${n}`)) n++; id = `provider-${n}`; }
    editorOriginal = c ? {...own(c), has_credential: c.has_credential === true} :
      {id, provider: 'openai', model: '', enabled: true, ...defaults.openai, max_output_tokens: 4096, has_credential: false};
    const value = editorOriginal;
    $('accountComputeProvider').value = value.provider;
    $('accountComputeApiKey').value = ''; $('accountComputeEnabled').checked = value.enabled;
    $('accountComputeHost').value = value.host; $('accountComputePort').value = value.port;
    $('accountComputeTransport').value = value.transport; $('accountComputeOutputTokens').value = value.max_output_tokens;
    $('accountComputeUseDefault').checked = !editorId || (snapshot.mode === 'account' && snapshot.selected_connector === editorId);
    $('accountComputeEditor').hidden = false; $('accountComputeRemove').hidden = !editorId;
    $('accountComputeAdvanced').open = false;
    label('accountComputeEditorTitle', editorId ? `Edit ${names[value.provider]}` : 'Connect a provider');
    label('accountComputeKeyStatus', value.has_credential ? 'API key saved · leave blank to keep it.' : 'No API key saved');
    label('accountComputeEditorNotice', ''); invalidateCatalog();
    if (editorId) void fetchModels();
    else $('accountComputeApiKey').focus();
  }
  async function persist(body, success) {
    const generation = ++epoch, token = currentToken(), hadUnsavedKey = Boolean($('accountComputeApiKey').value); setBusy(true);
    try {
      const result = extract(await request(endpoint, {method: 'POST', body}));
      if (!isCurrent(generation, token)) return false;
      snapshot = result; testResults.clear(); render(); label('accountComputeNotice', success); toast?.(success); return true;
    } catch (error) {
      if (!isCurrent(generation, token)) return false;
      const note = message(error);
      label(editorOriginal ? 'accountComputeEditorNotice' : 'accountComputeNotice', note);
      $('accountComputeDefault').value = selectedValue(); return false;
    } finally {
      for (const c of body.connectors) delete c.api_key;
      if (isCurrent(generation, token)) {
        $('accountComputeApiKey').value = '';
        if (hadUnsavedKey && editorOriginal) invalidateCatalog('The unsaved key was cleared. Re-enter it and fetch models again before retrying.');
        setBusy(false);
      }
    }
  }
  async function useDefault(value = $('accountComputeDefault').value) {
    if (busy || !snapshot || !authenticated()) return;
    if (editorOriginal) { label('accountComputeEditorNotice', 'Save or cancel your provider changes first.'); return; }
    const id = value.startsWith('account:') ? value.slice(8) : '';
    if (value !== 'node' && !snapshot.connectors.some(c => c.id === id && c.enabled)) return;
    await persist({revision: snapshot.revision, mode: id ? 'account' : 'node', selected_connector: id,
      connectors: snapshot.connectors.map(own)}, 'Default compute provider saved.');
  }
  async function save(event) {
    event.preventDefault();
    if (busy || !snapshot || !editorOriginal || !authenticated()) return;
    const c = draft(), key = $('accountComputeApiKey').value;
    if (!modelSelected()) { label('accountComputeEditorNotice', 'Fetch the current model list and choose a model before saving.'); $('accountComputeFetchModels').focus(); return; }
    const use = $('accountComputeUseDefault').checked;
    if (use && !c.enabled) { label('accountComputeEditorNotice', 'Enable this provider before using it as the default.'); return; }
    if (!c.enabled && snapshot.mode === 'account' && snapshot.selected_connector === c.id) {
      label('accountComputeEditorNotice', 'Choose another default provider before disabling this one.'); return;
    }
    if (key) c.api_key = key;
    const connectors = snapshot.connectors.filter(x => x.id !== c.id).map(own); connectors.push(c);
    await persist({revision: snapshot.revision, mode: use ? 'account' : snapshot.mode,
      selected_connector: use ? c.id : snapshot.selected_connector, connectors},
      use ? 'Provider saved and set as your default.' : 'Provider changes saved.');
  }
  async function remove() {
    if (busy || catalogBusy || !snapshot || !editorId || !authenticated()) return;
    if (snapshot.mode === 'account' && snapshot.selected_connector === editorId) {
      label('accountComputeEditorNotice', 'Choose another default provider before removing this one.'); return;
    }
    await persist({revision: snapshot.revision, mode: snapshot.mode,
      selected_connector: snapshot.selected_connector,
      connectors: snapshot.connectors.filter(c => c.id !== editorId).map(own)}, 'Provider removed.');
  }
  async function test(id) {
    if (busy || catalogBusy || !snapshot || !authenticated()) return;
    if (editorOriginal && (editorId !== id || dirty())) {
      label('accountComputeEditorNotice', 'Save your changes before testing.'); return;
    }
    const c = snapshot.connectors.find(x => x.id === id); if (!c) return;
    const generation = ++epoch, token = currentToken(), revision = snapshot.revision; setBusy(true);
    const display = (text, state = 'pending') => {
      label(`accountComputeTestResult-${id}`, text);
      const resultNode = $(`accountComputeTestResult-${id}`);
      if (resultNode) resultNode.dataset.state = state;
      if (editorId === id) label('accountComputeEditorNotice', text);
    };
    display('Testing saved connection…');
    try {
      const response = await request(`${endpoint}/${encodeURIComponent(id)}/test`, {method: 'POST', body: {revision}});
      if (!isCurrent(generation, token)) return;
      if (response?.ok !== true) throw {body: response};
      const result = response.data;
      if (!result || result.id !== id || result.revision !== revision || !Array.isArray(result.models) || result.generation_tested !== false)
        throw new Error('Unexpected connection test response');
      const text = result.default_model_available ?
        `Provider reachable · ${c.model} is listed. This does not verify the API key or generation access.` :
        'Provider reachable, but the saved model is not listed. Edit the provider and select a current model.';
      const state = result.default_model_available ? 'success' : 'warning';
      testResults.set(id, {text, state}); display(text, state);
    } catch (error) {
      if (!isCurrent(generation, token)) return;
      const text = `Connection test failed: ${message(error)}`; const state = 'error';
      testResults.set(id, {text, state}); display(text, state);
    } finally { if (isCurrent(generation, token)) setBusy(false); }
  }
  function clear() {
    epoch++; snapshot = null; busy = false; testResults.clear();
    if (!$('accountComputeForm')) return;
    $('accountComputeForm').reset(); closeEditor(); renderProviders();
    label('accountComputeNotice', 'Sign in to manage your compute providers.');
    label('accountComputePrice', 'Sign in to view the node tariff'); label('accountComputeAvailability', '');
  }
  function init(hooks) {
    if (ready || !$('accountComputeForm')) return;
    ({request, toast, openLogin, currentToken} = hooks); ready = true;
    $('accountComputeForm').addEventListener('submit', event => void save(event));
    $('accountComputeAdd').addEventListener('click', () => edit(null));
    $('accountComputeRefresh').addEventListener('click', () => void refresh({discardDraft: true}));
    $('accountComputeDefault').addEventListener('change', updateButtons);
    $('accountComputeApplyDefault').addEventListener('click', () => void useDefault());
    $('accountComputeCancel').addEventListener('click', () => { closeEditor(); renderProviders(); });
    $('accountComputeRemove').addEventListener('click', () => void remove());
    $('accountComputeTestEditor').addEventListener('click', () => void test(editorId));
    $('accountComputeFetchModels').addEventListener('click', () => void fetchModels());
    $('accountComputeProvider').addEventListener('change', () => {
      const provider = $('accountComputeProvider').value;
      $('accountComputeHost').value = defaults[provider].host; $('accountComputePort').value = defaults[provider].port;
      $('accountComputeTransport').value = defaults[provider].transport; $('accountComputeApiKey').value = '';
      label('accountComputeKeyStatus', editorOriginal?.has_credential ?
        'A key is saved for the original destination. Changing provider requires a new key.' : 'No API key saved');
      invalidateCatalog('Provider changed. Enter its API key and fetch its current model list.');
    });
    for (const event of ['input', 'change'])
      $('accountComputeApiKey').addEventListener(event, () => invalidateCatalog('API key changed. Fetch models again before selecting a model.'));
    for (const id of ['accountComputeHost', 'accountComputePort', 'accountComputeTransport']) {
      $(id).addEventListener('input', () => {
        $('accountComputeApiKey').value = '';
        invalidateCatalog('Endpoint changed. Enter a key for this destination, if required, and fetch models again.');
      });
      $(id).addEventListener('change', () => {
        $('accountComputeApiKey').value = '';
        invalidateCatalog('Endpoint changed. Enter a key for this destination, if required, and fetch models again.');
      });
    }
    for (const id of ['accountComputeModel', 'accountComputeEnabled', 'accountComputeOutputTokens', 'accountComputeUseDefault']) {
      $(id).addEventListener('input', updateButtons); $(id).addEventListener('change', updateButtons);
    }
    clear();
  }
  window.EcaiAccountCompute = {init, refresh, clear};
})();
