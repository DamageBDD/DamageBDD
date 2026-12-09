import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createHash} from 'node:crypto';
import {loadBrainData, validateBrainData} from '../../priv/static/js/ecai-insect-brain.js';

const base = new URL('../../priv/static/data/insect-brain/', import.meta.url);
const manifest = JSON.parse(await readFile(new URL('manifest.json', base), 'utf8'));
const raw = await readFile(new URL(manifest.dataset, base), 'utf8');
const data = JSON.parse(raw);

test('bundled measured anatomy passes the production loader and its SHA-256 manifest', async () => {
  const result = await loadBrainData({embedded: {manifest, raw}});
  assert.equal(result.hash, createHash('sha256').update(raw).digest('hex'));
  assert.equal(result.manifest.byteLength, Buffer.byteLength(raw));
  assert.equal(result.data.nodes.length, manifest.counts.neurons);
  assert.equal(result.data.edges.length, manifest.counts.edges);
  assert.equal(result.data.synapses.points.length * 2, manifest.counts.synapticSites);
  assert.equal(result.data.morphologies.reduce((n, m) => n + m.points.length, 0), manifest.counts.morphologyPoints);
  assert.equal(result.data.edges.reduce((n, e) => n + e.weight, 0), manifest.counts.edgeSynapses);
});

test('corrupt bytes and a missing content-addressed pin cannot be accepted', async () => {
  const changed = raw.replace('Drosophila', 'Xrosophila');
  assert.notEqual(changed, raw);
  await assert.rejects(loadBrainData({embedded: {manifest, raw: changed}}), /checksum mismatch/);
  await assert.rejects(loadBrainData({embedded: {manifest, raw: raw + ' '}}), /file size/);
  await assert.rejects(loadBrainData({embedded: {manifest: {...manifest, dataset: '../../unrelated.json'}, raw}}), /manifest/);
  await assert.rejects(loadBrainData({embedded: {manifest: {...manifest, byteLength: 12 * 1024 * 1024 + 1}, raw}}), /manifest/);
});

test('invalid graph references and reconstructed coordinates fail before rendering', () => {
  for (const mutate of [
    d => {d.nodes[1].id = d.nodes[0].id;},
    d => {d.nodes[0].x = Infinity;},
    d => {d.edges[0].target = 'not-an-existing-neuron';},
    d => {d.edges[0].weight = -1;},
    d => {d.morphologies[0].points[0][3] = 0;},
    d => {d.synapses.points[0][2] = NaN;}
  ]) {
    const malformed = structuredClone(data); mutate(malformed);
    assert.throws(() => validateBrainData(malformed));
  }
});

test('streamed manifest bytes are bounded even without a Content-Length header', async t => {
  const original = globalThis.fetch; t.after(() => { globalThis.fetch = original; });
  let canceled = false;
  globalThis.fetch = async () => new Response(new ReadableStream({
    pull(controller) { controller.enqueue(new Uint8Array(128000)); },
    cancel() { canceled = true; }
  }), {status: 200});
  await assert.rejects(loadBrainData(), /supported size/);
  assert.equal(canceled, true, 'Oversized stream was not canceled');
});

test('successful fetch uses only the local manifest and its exact data object', async t => {
  const original = globalThis.fetch; t.after(() => { globalThis.fetch = original; });
  const requests = [];
  globalThis.fetch = async (url, options) => {
    requests.push({url: String(url), options});
    return new Response(String(url).endsWith('/manifest.json') ? JSON.stringify(manifest) : raw, {status: 200});
  };
  const result = await loadBrainData();
  assert.equal(result.hash, manifest.sha256);
  assert.equal(requests.length, 2);
  assert.ok(requests[0].url.endsWith('/insect-brain/manifest.json'));
  assert.ok(requests[1].url.endsWith('/insect-brain/' + manifest.dataset));
  assert.ok(requests.every(request => request.options.redirect === 'error' && request.options.credentials === 'same-origin'));
});
