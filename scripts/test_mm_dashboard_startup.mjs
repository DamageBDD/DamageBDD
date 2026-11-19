import {readFile} from 'node:fs/promises';
import assert from 'node:assert/strict';
import test from 'node:test';
import {webcrypto} from 'node:crypto';
const source = await readFile(new URL('../apps/damage/priv/ui/treasury-allocation/model.js', import.meta.url), 'utf8');
const {newRequestId} = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`);
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
test('uses the native UUID method with its receiver', () => {
  const c = {randomUUID() { assert.equal(this, c); return '00000000-0000-4000-8000-000000000000'; }};
  assert.match(newRequestId(c), uuid);
});
test('strong RNG fallback sets RFC version and variant bits', () => {
  let calls = 0;
  const c = {getRandomValues(bytes) { assert.equal(this, c); calls++; bytes.fill(255); return bytes; }};
  assert.equal(newRequestId(c), 'ffffffff-ffff-4fff-bfff-ffffffffffff');
  assert.equal(calls, 1);
});
test('unavailable randomUUID falls back without insecure randomness', () => {
  const c = {randomUUID() { throw new Error('not supported'); }, getRandomValues: a => a.fill(0)};
  assert.equal(newRequestId(c), '00000000-0000-4000-8000-000000000000');
});
test('missing cryptographic RNG fails closed', () => {
  for (const c of [null, {}, {randomUUID: null}]) assert.throws(() => newRequestId(c), /secure_random_unavailable/);
});
test('RNG exceptions fail closed', () => {
  assert.throws(() => newRequestId({getRandomValues() { throw new Error('fixture'); }}), /secure_random_unavailable/);
});
test('native and fallback generation produce valid distinct identifiers', () => {
  const fallback = {getRandomValues: webcrypto.getRandomValues.bind(webcrypto)};
  const generated = new Set();
  for (let i = 0; i < 1000; i++) {
    const id = newRequestId(i % 2 ? webcrypto : fallback);
    assert.match(id, uuid); assert(!generated.has(id)); generated.add(id);
  }
});
test('the installed HTML uses the external guarded bootstrap', async () => {
  const html = await readFile(new URL('../apps/damage/priv/ui/treasury-allocation/index.html', import.meta.url), 'utf8');
  assert.match(html, /<script defer src="\/dashboard\/node\/allocation\/bootstrap.js"><\/script>/);
  assert(!html.includes('type="module" src="/dashboard/node/allocation/app.js"'));
  const handler = await readFile(new URL('../apps/damage/src/damage_mm_allocation_http.erl', import.meta.url), 'utf8');
  assert(handler.includes('{<<"bootstrap.js">>,<<"text/javascript; charset=utf-8">>}'));
});
