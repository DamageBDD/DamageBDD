import test from 'node:test';
import assert from 'node:assert/strict';
import {BridgeAPI, BridgeError, validateLocalpart, xmlEscape, bareJid, isTerminal} from '../../priv/jabber/api.js';
import {JabberSocket} from '../../priv/jabber/xmpp.js';
const response = (body, owner = 'alice', status = 200) => new Response(JSON.stringify(body), {
  status, headers: {'content-type':'application/json', ...(owner ? {'x-damage-account':owner} : {})}
});
test('cookie requests carry CSRF marker, no-store, and no URL credentials', async () => {
  let sent;
  const api = new BridgeAPI({fetchImpl:async (path, opts) => {sent = {path, opts}; return response({owner:'alice'});}});
  await api.call('/api/jabber/account');
  await api.call('/api/jabber/registrations', {method:'POST', key:'key-0001', body:{localpart:'alice'}});
  assert.equal(sent.opts.credentials, 'same-origin');
  assert.equal(sent.opts.cache, 'no-store');
  assert.equal(sent.opts.headers.get('x-damage-csrf'), '1');
  assert.equal(sent.opts.headers.get('x-damage-account'), 'alice');
  assert.equal(sent.opts.headers.get('idempotency-key'), 'key-0001');
  assert.equal(sent.opts.headers.get('authorization'), null);
  assert.deepEqual(JSON.parse(sent.opts.body), {localpart:'alice'});
});
test('host-provided bearer callback is used without persistent token storage', async () => {
  let auth;
  const api = new BridgeAPI({authHeaders:async () => ({Authorization:'Bearer disposable'}),
    fetchImpl:async (_, opts) => {auth = opts.headers.get('authorization'); return response({});}});
  await api.call('/api/chat/capabilities');
  assert.equal(auth, 'Bearer disposable');
});
test('response identity change aborts and clears the old owner', async () => {
  let n = 0;
  const api = new BridgeAPI({fetchImpl:async () => response({}, ++n === 1 ? 'alice' : 'bob')});
  await api.call('/api/jabber/account');
  await assert.rejects(api.call('/api/jabber/account'), {code:'AUTH_CHANGED'});
  assert.equal(api.owner, null);
});
test('server AUTH_CHANGED is never rendered as a successful response', async () => {
  const api = new BridgeAPI({fetchImpl:async () => response({error:{code:'AUTH_CHANGED'}}, null, 409)});
  api.owner = 'alice';
  await assert.rejects(api.call('/api/jabber/account'), {code:'AUTH_CHANGED',status:409});
  assert.equal(api.owner, null);
});
test('401 clears in-memory identity', async () => {
  const api = new BridgeAPI({fetchImpl:async () => response({error:{code:'UNAUTHORIZED'}}, null, 401)});
  api.owner = 'alice';
  await assert.rejects(api.call('/api/jabber/account'), {status:401});
  assert.equal(api.owner, null);
});
test('late response from a previous auth generation is rejected even if fetch ignores abort', async () => {
  let resolve;
  const api = new BridgeAPI({fetchImpl:() => new Promise(r => {resolve = r;})});
  const promise = api.call('/api/chat/capabilities');
  await new Promise(r => setImmediate(r));
  api.reset(); resolve(response({private:'old owner data'}));
  await assert.rejects(promise, {code:'AUTH_CHANGED'});
});
test('logout during asynchronous auth header acquisition prevents request', async () => {
  let resolve, called = false;
  const api = new BridgeAPI({authHeaders:() => new Promise(r => {resolve = r;}),
    fetchImpl:async () => {called = true; return response({});}});
  const promise = api.call('/api/jabber/account');
  api.reset(); resolve({});
  await assert.rejects(promise, {code:'AUTH_CHANGED'});
  assert.equal(called, false);
});
test('foreign paths never reach fetch', async () => {
  const api = new BridgeAPI({fetchImpl:() => {throw Error('must not fetch');}});
  for (const path of ['https://evil.example/api/chat/x', '//evil.example', '/api/admin'])
    await assert.rejects(api.call(path), {code:'INVALID_PATH'});
});
test('malformed response is a failure, not fabricated content', async () => {
  const api = new BridgeAPI({fetchImpl:async () => new Response('<html>error</html>', {status:502})});
  await assert.rejects(api.call('/api/chat/capabilities'), {code:'INVALID_RESPONSE',status:502});
});
test('localpart canonicalisation is rejection, not silent renaming', () => {
  for (const x of ['alice', 'alice-123', 'a.b_c']) assert.ok(validateLocalpart(x));
  for (const x of ['AlIce', 'admin', 'ecai', 'ab', 'a@b', '../x', 'x'.repeat(33), 'álîce'])
    assert.equal(validateLocalpart(x), false, x);
});
test('XML text and attribute boundaries are escaped', () => {
  assert.equal(xmlEscape('<&>"\''), '&lt;&amp;&gt;&quot;&apos;');
  assert.equal(bareJid('alice@chat.example.org'), 'alice@chat.example.org');
  assert.throws(() => bareJid('alice@host/resource'), {code:'INVALID_JID'});
});
test('terminal request states do not include pending or running', () => {
  for (const s of ['completed', 'failed', 'unknown', 'cancelled']) assert.ok(isTerminal(s));
  for (const s of ['pending', 'running', 'invented']) assert.equal(isTerminal(s), false);
});
test('XMPP rejects plaintext endpoints before creating a socket', () => {
  const xmpp = new JabberSocket();
  assert.throws(() => xmpp.connect({websocket_url:'ws://chat.example/ws'}), {code:'INSECURE_XMPP_ENDPOINT'});
});
test('XMPP rejects expired or wrong-mechanism credentials', () => {
  const xmpp = new JabberSocket();
  for (const extra of [{expires_at:0}, {token:''}, {mechanism:'PLAIN'}]) {
    assert.throws(() => xmpp.connect({websocket_url:'wss://chat.example/ws',jid:'alice@chat.example',
      token:'disposable',expires_at:Date.now()/1000+60,mechanism:'X-OAUTH2',...extra}), {code:'INVALID_XMPP_CREDENTIAL'});
  }
});
