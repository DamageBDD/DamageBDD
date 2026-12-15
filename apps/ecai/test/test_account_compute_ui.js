'use strict';
// Exercise the shipped controller against a DOM/API stand-in. No real network.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const {webcrypto} = require('node:crypto');
const root = path.resolve(__dirname, '..');
const html = fs.readFileSync(path.join(root, 'priv/templates/ui/dashboard/compute_settings.mustache'), 'utf8');
const source = fs.readFileSync(path.join(root, 'priv/static/js/ecai-account-compute.js'), 'utf8');
const elements = new Map();
class Element {
  constructor(tag = 'div', id = '') {
    this.tagName = tag.toUpperCase(); this.value = ''; this.checked = false;
    this.disabled = false; this.hidden = false; this.children = [];
    this.listeners = {}; this.textContent = ''; this.dataset = {};
    this.attributes = {}; this.style = {}; this.className = ''; this.title = '';
    this.id = id;
  }
  set id(id) { this._id = id; if (id) elements.set(id, this); }
  get id() { return this._id; }
  addEventListener(type, callback) { (this.listeners[type] ||= []).push(callback); }
  fire(type) {
    if (this.disabled && ['click', 'change', 'input'].includes(type)) return;
    for (const fn of this.listeners[type] || []) fn({preventDefault() {}, target: this, currentTarget: this});
  }
  replaceChildren(...children) { this.children = children; }
  append(...children) { this.children.push(...children); }
  setAttribute(key, value) { this.attributes[key] = String(value); }
  getAttribute(key) { return this.attributes[key]; }
  focus() { this.focused = true; }
  scrollIntoView() {}
  reset() {}
  checkValidity() { return true; }
  reportValidity() { return true; }
}
for (const match of html.matchAll(/<([a-z][a-z0-9-]*)\b[^>]*\bid="([^"]+)"/g))
  new Element(match[1], match[2]);
const $ = id => { assert.ok(elements.has(id), `Template/controller missing ${id}`); return elements.get(id); };
const sandbox = {window: {}, crypto: webcrypto, document: {
  getElementById: id => elements.get(id) || null,
  createElement: tag => new Element(tag),
  createTextNode: text => ({textContent: text})
}};
vm.runInNewContext(source, sandbox, {filename: 'ecai-account-compute.js'});
const api = sandbox.window.EcaiAccountCompute;
const billing = {available: true, currency: 'DAMAGE', price_units: 123456789,
  decimals: 8, unit: 'inference_request'};
const exactModel = 'Vendor/Model:Tag-2026';
const secondModel = 'another/vendor-model:v2';
let token = 'account-a-token', pendingGet = null, pendingProbe = null, failSave = null, failProbe = null;
let probeModelAvailable = true, catalogModels = [exactModel, secondModel], catalogQueue = [];
let settings = {revision: 0, mode: 'node', selected_connector: '', connectors: [], billing};
const calls = [];
const response = data => ({ok: true, data: structuredClone(data)});
const catalogReply = (body, models = catalogModels) => response({id: body.connector.id,
  revision: body.revision, models, generation_tested: false, elapsed_ms: 12});
function applySave(body) {
  const previous = settings.connectors;
  settings = {...structuredClone(body), revision: settings.revision + 1, billing};
  settings.connectors = settings.connectors.map(c => {
    const old = previous.find(p => p.id === c.id);
    const n = {...c, has_credential: Boolean(c.api_key) || Boolean(old?.has_credential)};
    delete n.api_key; return n;
  });
  return response(settings);
}
const request = async (route, options = {}) => {
  calls.push({route, ...structuredClone(options)});
  if (route === '/ecai/compute/connectors/models') {
    assert.equal(options.method, 'POST');
    assert.deepEqual(Object.keys(options.body).sort(), ['connector', 'revision']);
    assert.deepEqual(Object.keys(options.body.connector).filter(k => k !== 'api_key').sort(),
      ['host', 'id', 'port', 'provider', 'transport']);
    assert.equal(Object.hasOwn(options.body.connector, 'model'), false);
    const queued = catalogQueue.shift();
    return queued ? queued(options.body) : catalogReply(options.body);
  }
  if (route.endsWith('/test')) {
    const id = decodeURIComponent(route.split('/').at(-2));
    const c = settings.connectors.find(p => p.id === id);
    assert.ok(c, 'Only a saved account provider can be tested');
    assert.deepEqual(Object.keys(options.body), ['revision']);
    assert.equal(options.body.revision, settings.revision);
    if (pendingProbe) return pendingProbe;
    if (failProbe) { const failure = failProbe; failProbe = null; return failure; }
    return response({id, revision: settings.revision, models: probeModelAvailable ? [c.model] : ['another-model'],
      default_model_available: probeModelAvailable, generation_tested: false, elapsed_ms: 12});
  }
  assert.equal(route, '/ecai/compute/connectors');
  if (options.method === 'POST') {
    if (failSave) { const failure = failSave; failSave = null; throw failure; }
    return applySave(options.body);
  }
  return pendingGet || response(settings);
};
const settle = async () => { for (let i = 0; i < 5; i++) await new Promise(resolve => setImmediate(resolve)); };
const value = (id, v) => { $(id).value = v; $(id).fire('input'); $(id).fire('change'); };
const writeCalls = () => calls.filter(c => c.method === 'POST' && c.route === '/ecai/compute/connectors');
const probeCalls = () => calls.filter(c => c.route.endsWith('/test'));
const catalogCalls = () => calls.filter(c => c.route.endsWith('/models'));
const text = element => [element.textContent, ...element.children.map(text)].join(' ');
const modelsShown = () => $('accountComputeModel').children.map(option => option.value).filter(Boolean);
const catalogText = () => text($('accountComputeCatalogStatus')) + ' ' + text($('accountComputeCatalogWarning'));
async function fetchModels() { $('accountComputeFetchModels').fire('click'); await settle(); }
function holdCatalog() {
  let resolve, body;
  const promise = new Promise(r => { resolve = r; });
  catalogQueue.push(requestBody => { body = structuredClone(requestBody); return promise; });
  return {finish(models) { assert.ok(body, 'Expected pending catalog request'); resolve(catalogReply(body, models)); }};
}
(async () => {
  api.init({request, currentToken: () => token, toast() {}, openLogin() {}});
  assert.equal($('accountComputeFields').disabled, true);
  await api.refresh();
  assert.equal($('accountComputeDefault').value, 'node');
  assert.equal($('accountComputeDefault').children.length, 1);
  assert.equal($('accountComputeEmpty').hidden, false);
  assert.equal($('accountComputePrice').textContent, '1.23456789 DAMAGE / request');
  assert.equal($('accountComputeEditor').hidden, true);
  assert.equal($('accountComputeModel').tagName, 'SELECT', 'Models must be selected from a live catalog');

  // New provider: credential -> fetch -> exact selection -> save. Discovery
  // never creates a connector, generates output, or silently chooses a model.
  $('accountComputeAdd').fire('click');
  assert.equal($('accountComputeEditor').hidden, false);
  assert.equal($('accountComputeUseDefault').checked, true);
  assert.equal($('accountComputeSave').disabled, true);
  assert.equal($('accountComputeTestEditor').disabled, true);
  value('accountComputeApiKey', 'test-write-only-key');
  await fetchModels();
  assert.equal(catalogCalls().length, 1);
  assert.equal(writeCalls().length, 0);
  assert.equal(probeCalls().length, 0);
  assert.deepEqual(modelsShown(), catalogModels);
  assert.equal($('accountComputeModel').value, '');
  assert.equal($('accountComputeSave').disabled, true);
  assert.equal($('accountComputeApiKey').value, 'test-write-only-key', 'Draft key remains available for the subsequent save');
  assert.equal(catalogCalls()[0].body.connector.api_key, 'test-write-only-key');
  value('accountComputeModel', 'invented-model');
  $('accountComputeForm').fire('submit'); await settle();
  assert.equal(writeCalls().length, 0, 'A synthetic value outside the returned catalog cannot be saved');
  value('accountComputeModel', exactModel);
  assert.equal($('accountComputeSave').disabled, false);
  $('accountComputeForm').fire('submit'); await settle();
  const firstSave = writeCalls()[0].body, id = firstSave.selected_connector;
  assert.ok(id);
  assert.equal(firstSave.mode, 'account');
  assert.equal(firstSave.connectors[0].api_key, 'test-write-only-key');
  assert.equal(firstSave.connectors[0].model, exactModel, 'Case, slash and tag are preserved exactly');
  assert.equal(Object.hasOwn(firstSave.connectors[0], 'has_credential'), false);
  assert.equal($('accountComputeDefault').value, `account:${id}`);
  assert.equal($('accountComputeApiKey').value, '');
  assert.match($(`accountComputeKey-${id}`).textContent, /API key saved/i);

  // Saved edit reloads fresh model data using only the owned saved credential.
  let beforeCatalog = catalogCalls().length;
  $(`accountComputeEdit-${id}`).fire('click'); await settle();
  assert.equal(catalogCalls().length, beforeCatalog + 1);
  assert.equal(Object.hasOwn(catalogCalls().at(-1).body.connector, 'api_key'), false);
  assert.equal($('accountComputeApiKey').value, '');
  assert.equal($('accountComputeModel').value, exactModel);
  assert.equal($('accountComputeUseDefault').checked, true);
  assert.equal($('accountComputeUseDefault').disabled, true);
  assert.equal($('accountComputeDefaultHelp').hidden, false);
  $('accountComputeUseDefault').checked = false;
  value('accountComputeModel', secondModel);
  assert.equal($('accountComputeUseDefault').checked, true);
  assert.equal($('accountComputeTestEditor').disabled, true);
  $('accountComputeForm').fire('submit'); await settle();
  assert.equal(settings.connectors[0].model, secondModel);
  assert.equal(Object.hasOwn(writeCalls().at(-1).body.connectors[0], 'api_key'), false);
  assert.equal(settings.selected_connector, id);
  assert.match($(`accountComputeKey-${id}`).textContent, /API key saved/i);

  // Every edit fetches anew. A removed saved model is never normalized,
  // replaced with the first result, or accepted without a current selection.
  catalogModels = [exactModel]; beforeCatalog = catalogCalls().length;
  $(`accountComputeEdit-${id}`).fire('click'); await settle();
  assert.equal(catalogCalls().length, beforeCatalog + 1);
  assert.equal($('accountComputeModel').value, '');
  assert.equal($('accountComputeSave').disabled, true);
  assert.match(catalogText(), /not|missing|unavailable|no longer/i);
  assert.equal(settings.connectors[0].model, secondModel);
  $('accountComputeCancel').fire('click');
  catalogModels = [exactModel, secondModel];

  // Catalog failures and empty results never leave an old model selectable.
  catalogQueue.push(() => ({ok: false, error: 'connection_auth_failed'}));
  $(`accountComputeEdit-${id}`).fire('click'); await settle();
  assert.equal($('accountComputeSave').disabled, true);
  assert.deepEqual(modelsShown(), []);
  assert.match(catalogText(), /failed|rejected|key/i);
  catalogModels = []; await fetchModels();
  assert.equal($('accountComputeSave').disabled, true);
  assert.deepEqual(modelsShown(), []);
  assert.match(catalogText(), /no|empty/i);
  catalogModels = [exactModel, secondModel]; await fetchModels();
  assert.deepEqual(modelsShown(), catalogModels);
  $('accountComputeCancel').fire('click');

  // A saved-connection test remains a separate read operation and never claims
  // inference was run. Failures do not fall back to paid node compute.
  $(`accountComputeTest-${id}`).fire('click'); await settle();
  assert.equal(probeCalls().length, 1);
  assert.equal(JSON.stringify(probeCalls()[0]).includes('test-write-only-key'), false);
  assert.match($(`accountComputeTestResult-${id}`).textContent, /reachable|connected|available/i);
  probeModelAvailable = false;
  $(`accountComputeTest-${id}`).fire('click'); await settle();
  assert.match($(`accountComputeTestResult-${id}`).textContent, /unavailable|not|missing/i);
  assert.equal(settings.mode, 'account');
  probeModelAvailable = true;
  failProbe = {ok: false, error: 'connection_auth_failed'};
  $(`accountComputeTest-${id}`).fire('click'); await settle();
  assert.equal($(`accountComputeTestResult-${id}`).dataset.state, 'error');
  assert.equal(settings.selected_connector, id);

  // Replacing a key invalidates the fetched catalog; older in-flight results
  // cannot restore models after another key has been entered.
  $(`accountComputeEdit-${id}`).fire('click'); await settle();
  value('accountComputeApiKey', 'replacement-key-one');
  assert.equal($('accountComputeSave').disabled, true);
  assert.deepEqual(modelsShown(), []);
  const oldKeyCatalog = holdCatalog(); $('accountComputeFetchModels').fire('click');
  assert.equal($('accountComputeFields').disabled, false, 'Fields remain editable during discovery');
  value('accountComputeApiKey', 'replacement-key-two');
  await fetchModels();
  value('accountComputeModel', exactModel);
  oldKeyCatalog.finish(['stale-key-model']); await settle();
  assert.deepEqual(modelsShown(), catalogModels);
  assert.equal($('accountComputeApiKey').value, 'replacement-key-two');
  assert.equal($('accountComputeModel').value, exactModel);
  $('accountComputeCancel').fire('click');
  assert.equal($('accountComputeApiKey').value, '');

  // Provider and endpoint edits clear credentials, invalidate choices and fence
  // responses produced for the original destination, even within one editor.
  const oldProviderCatalog = holdCatalog();
  $(`accountComputeEdit-${id}`).fire('click');
  value('accountComputeApiKey', 'must-not-follow-provider');
  value('accountComputeProvider', 'anthropic');
  assert.equal($('accountComputeApiKey').value, '');
  assert.equal($('accountComputeHost').value, 'api.anthropic.com');
  assert.deepEqual(modelsShown(), []);
  oldProviderCatalog.finish(['stale-provider-model']); await settle();
  assert.deepEqual(modelsShown(), []);
  value('accountComputeApiKey', 'new-anthropic-key');
  const oldEndpointCatalog = holdCatalog(); $('accountComputeFetchModels').fire('click');
  value('accountComputeHost', 'different.example.com');
  assert.equal($('accountComputeApiKey').value, '');
  oldEndpointCatalog.finish(['stale-endpoint-model']); await settle();
  assert.deepEqual(modelsShown(), []);
  assert.equal($('accountComputeSave').disabled, true);
  $('accountComputeCancel').fire('click');

  // Closing one editor and opening another is another catalog boundary.
  const oldEditorCatalog = holdCatalog();
  $(`accountComputeEdit-${id}`).fire('click');
  $('accountComputeCancel').fire('click');
  $('accountComputeAdd').fire('click');
  oldEditorCatalog.finish(['stale-editor-model']); await settle();
  assert.deepEqual(modelsShown(), []);
  assert.equal($('accountComputeSave').disabled, true);
  $('accountComputeCancel').fire('click');

  // The main default route remains usable without fetching a catalog.
  beforeCatalog = catalogCalls().length;
  value('accountComputeDefault', 'node');
  $('accountComputeApplyDefault').fire('click'); await settle();
  assert.equal(settings.mode, 'node');
  assert.equal(settings.selected_connector, '');
  assert.equal(catalogCalls().length, beforeCatalog);
  assert.equal(settings.connectors[0].has_credential, true);

  // Removing a saved provider is blocked during discovery. Once its fresh
  // catalog settles, the nondefault provider can be removed normally.
  const pendingRemoveCatalog = holdCatalog();
  $(`accountComputeEdit-${id}`).fire('click');
  const writesBeforeRemove = writeCalls().length;
  assert.equal($('accountComputeRemove').disabled, true);
  $('accountComputeRemove').fire('click'); await settle();
  assert.equal(writeCalls().length, writesBeforeRemove);
  pendingRemoveCatalog.finish(catalogModels); await settle();
  assert.equal($('accountComputeRemove').disabled, false);

  // A failed removal also clears any typed replacement credential. Even
  // though removal never sends that key, its catalog cannot remain trusted
  // after the editor has reverted to the account's saved credential.
  value('accountComputeApiKey', 'replacement-key-before-remove');
  await fetchModels(); value('accountComputeModel', exactModel);
  assert.equal($('accountComputeSave').disabled, false);
  failSave = {body: {error: 'stale_revision'}};
  $('accountComputeRemove').fire('click'); await settle();
  const failedRemoval = writeCalls().at(-1).body;
  assert.equal(failedRemoval.connectors.some(c => c.id === id), false);
  assert.equal(failedRemoval.connectors.some(c => Object.hasOwn(c, 'api_key')), false);
  assert.equal(JSON.stringify(failedRemoval).includes('replacement-key-before-remove'), false);
  assert.equal($('accountComputeApiKey').value, '');
  assert.deepEqual(modelsShown(), []);
  assert.equal($('accountComputeSave').disabled, true);
  assert.equal(settings.connectors.length, 1);
  assert.equal(settings.connectors[0].id, id);
  $('accountComputeCancel').fire('click');

  // A failed save clears the write-only draft key and never creates a fake
  // saved badge/default. A fresh fetch is needed after the credential is erased.
  $('accountComputeAdd').fire('click');
  value('accountComputeApiKey', 'discard-after-failure'); await fetchModels();
  value('accountComputeModel', exactModel);
  failSave = {body: {error: 'stale_revision'}};
  $('accountComputeForm').fire('submit'); await settle();
  assert.equal($('accountComputeApiKey').value, '');
  assert.equal(settings.connectors.length, 1);
  assert.equal(settings.mode, 'node');
  assert.equal($('accountComputeSave').disabled, true);
  assert.match(text($('accountComputeEditorNotice')), /changed|refresh|stale/i);
  $('accountComputeCancel').fire('click');

  // Disabled providers stay manageable but cannot be selected as the default.
  settings.connectors.push({...settings.connectors[0], id: 'disabled-provider', enabled: false, has_credential: false});
  settings.revision++; await api.refresh();
  assert.match($('accountComputeKey-disabled-provider').textContent, /No API key saved/i);
  assert.equal($('accountComputeDefault').children.some(o => o.value === 'account:disabled-provider'), false);
  $(`accountComputeEdit-${id}`).fire('click'); await settle();
  assert.equal($('accountComputeUseDefault').checked, false);
  assert.equal($('accountComputeUseDefault').disabled, false);
  assert.equal($('accountComputeDefaultHelp').hidden, true);
  $('accountComputeCancel').fire('click');

  // Old-account model discovery cannot populate a new account's provider form.
  const oldAccountCatalog = holdCatalog();
  $(`accountComputeEdit-${id}`).fire('click');
  token = 'account-b-token'; api.clear();
  settings = {revision: 0, mode: 'node', selected_connector: '', connectors: [], billing};
  await api.refresh(); $('accountComputeAdd').fire('click');
  oldAccountCatalog.finish(['old-account-model']); await settle();
  assert.deepEqual(modelsShown(), []);
  assert.equal($('accountComputeApiKey').value, '');
  assert.equal($('accountComputeSave').disabled, true);
  assert.equal($('accountComputeConnections').children.length, 0);
  $('accountComputeCancel').fire('click');

  // The same session fence applies to settings reads.
  let resolveGet;
  pendingGet = new Promise(resolve => { resolveGet = resolve; });
  const refresh = api.refresh();
  token = 'account-c-token'; api.clear();
  resolveGet(response({...settings, connectors: [{id, model: 'old-account', enabled: true}]})); await refresh;
  assert.equal($('accountComputeFields').disabled, true);
  assert.equal($('accountComputeApiKey').value, '');
  assert.equal($('accountComputeConnections').children.length, 0);
  assert.equal($('accountComputeDefault').value, 'node');
  console.log('Account compute UI: live model catalogs, exact selection, fresh saved-key reads, missing models, credential lifecycle and stale-response isolation passed');
})().catch(error => { console.error(error); process.exitCode = 1; });
