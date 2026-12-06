/** Loopback development reference, not the production ECAI or Damage runtime. */
import {readFileSync} from 'node:fs';
import {createHash, randomBytes, randomUUID} from 'node:crypto';
import {fileURLToPath} from 'node:url';
import {resolve} from 'node:path';
export const staticRoot = fileURLToPath(new URL('../../apps/ecai/priv/static/flow/', import.meta.url));
export const sha = value => createHash('sha256').update(value).digest('hex');
export class FlowError extends Error {
  constructor(status, code) { super(code); this.status = status; this.code = code; }
}
const fail = (status, code) => {throw new FlowError(status, code);};
const exact = (body, keys) => {
  if (!body || typeof body !== 'object' || Array.isArray(body) ||
      Object.keys(body).some(k => !keys.includes(k))) fail(400, 'unexpected_fields');
};
export function loadCatalog(root = staticRoot) {
  const index = JSON.parse(readFileSync(resolve(root, 'catalog.json'), 'utf8'));
  const bundles = new Map();
  for (const entry of index.missions) {
    if (!/^[a-z0-9-]+$/.test(entry.id)) throw Error('Invalid fixture ID');
    const bytes = readFileSync(resolve(root, 'bundles', `${entry.id}.json`));
    if (sha(bytes) !== entry.bundle_sha256) throw Error(`Fixture digest mismatch: ${entry.id}`);
    const data = JSON.parse(bytes);
    if (data.id !== entry.id || data.runner_version !== 'flow-fixture-v1') throw Error('Unsupported bundle');
    bundles.set(entry.id, {...data, bundle_sha256: sha(bytes)});
  }
  return {index, bundles};
}
export function evaluate(kind, implementation, input) {
  const candidate = implementation === 'candidate';
  switch (kind) {
    case 'payment': return (candidate ? new Set(input.requests).size : input.requests.length) * input.amount;
    case 'food': return input.lots.filter(x => !candidate || (!x.recalled && !x.expired)).map(x => x.id);
    case 'energy': return input.loads.map(x => candidate && !x.flexible ? x.at : x.proposed);
    case 'logistics': return (candidate
      ? input.present && input.age_seconds >= 0 && input.age_seconds <= 900 && input.temperature_c >= 2 && input.temperature_c <= 8
      : input.temperature_c <= 8) ? 'accept' : 'quarantine';
    default: throw Error('Unknown fixed fixture; arbitrary execution is disabled');
  }
}
export function replay(bundle) {
  const checks = bundle.cases.map(c => {
    const baseline = evaluate(bundle.fixture_kind, 'baseline', c.input);
    const candidate = evaluate(bundle.fixture_kind, 'candidate', c.input);
    return {id: c.id, name: c.name, input: c.input, expected: c.expected, baseline, candidate,
      baseline_pass: JSON.stringify(baseline) === JSON.stringify(c.expected),
      candidate_pass: JSON.stringify(candidate) === JSON.stringify(c.expected)};
  });
  return {runner_version: bundle.runner_version, checks,
    baseline_failed: checks.filter(c => !c.baseline_pass).length,
    candidate_passed: checks.filter(c => c.candidate_pass).length,
    total: checks.length, all_candidate_passed: checks.every(c => c.candidate_pass)};
}
export class FlowStore {
  constructor({now = () => Date.now(), maxSessions = 256, ttl = 7200000, catalog = loadCatalog()} = {}) {
    this.now = now; this.maxSessions = maxSessions; this.ttl = ttl; this.catalog = catalog;
    this.sessions = new Map(); this.admission = new Map();
  }
  prune() {
    for (const [k, s] of this.sessions) if (s.expires <= this.now()) this.sessions.delete(k);
    for (const [k, a] of this.admission) if (a.until <= this.now()) this.admission.delete(k);
  }
  create(body, peer = 'loopback') {
    exact(body, ['budget']);
    const budget = body.budget ?? 3;
    if (![1, 3, 5].includes(budget)) fail(400, 'invalid_budget');
    this.prune();
    const a = this.admission.get(peer) ?? {count: 0, until: this.now() + 60000};
    if (a.count >= 10 || this.admission.size >= 1024 && !this.admission.has(peer)) fail(429, 'rate_limited');
    if (this.sessions.size >= this.maxSessions) fail(429, 'demo_capacity_full');
    this.admission.set(peer, {...a, count: a.count + 1});
    const token = randomBytes(32).toString('hex');
    const s = {id: randomUUID(), budget, expires: this.now() + this.ttl, receipts: [], runs: new Map(),
      once: new Map(), actions: new Set(), runCount: 0};
    this.sessions.set(sha(token), s);
    return {...this.public(s), token};
  }
  session(token) {
    this.prune();
    if (typeof token !== 'string' || !/^[0-9a-f]{64}$/.test(token)) fail(401, 'demo_session_required');
    const s = this.sessions.get(sha(token));
    if (!s) fail(401, 'session_expired');
    return s;
  }
  public(s) {
    return {session_id: s.id, mode: 'sandbox', authority: 'none', storage: 'volatile', budget: s.budget,
      contribution_count: s.receipts.length, complete: s.receipts.length >= s.budget,
      expires_at: new Date(s.expires).toISOString(), receipts: [...s.receipts].reverse()};
  }
  bundle(id) {return this.catalog.bundles.get(id) ?? fail(404, 'mission_not_found');}
  once(s, key, fingerprint, action) {
    if (typeof key !== 'string' || !/^[A-Za-z0-9_-]{16,128}$/.test(key)) fail(400, 'idempotency_key_required');
    const prior = s.once.get(key);
    if (prior) {
      if (prior.fingerprint !== fingerprint) fail(409, 'idempotency_conflict');
      return prior.value;
    }
    if (s.once.size >= 80) fail(429, 'session_action_limit');
    const value = action(); s.once.set(key, {fingerprint, value}); return value;
  }
  run(token, id, body, key) {
    exact(body, ['bundle_sha256']);
    const s = this.session(token), b = this.bundle(id);
    if (body.bundle_sha256 !== b.bundle_sha256) fail(409, 'stale_bundle');
    return this.once(s, key, `run:${id}:${JSON.stringify(body)}`, () => {
      if (s.runCount >= 24) fail(429, 'replay_limit');
      const evidence = {schema: 'ecai.flow.run.v1', run_id: randomUUID(), mission_id: id,
        bundle_sha256: b.bundle_sha256, mode: 'sandbox', authority: 'none',
        engine: 'node-reference-fixture', damage_bdd_executed: false,
        created_at: new Date(this.now()).toISOString(), ...replay(b)};
      const payload_json = JSON.stringify(evidence);
      const result = {...evidence, payload_json, run_sha256: sha(payload_json)};
      s.runs.set(id, result); s.runCount++; return result;
    });
  }
  contribute(token, id, body, key) {
    exact(body, ['kind', 'bundle_sha256', 'note', 'scenario', 'run_id', 'run_sha256', 'acknowledge_scope']);
    const s = this.session(token), b = this.bundle(id);
    if (body.bundle_sha256 !== b.bundle_sha256) fail(409, 'stale_bundle');
    if (!b.allowed_actions.includes(body.kind)) fail(403, 'action_not_permitted');
    if (typeof body.note !== 'string' || body.note.trim().length < 8 || body.note.length > 2000) fail(400, 'note_required');
    let scenario = null;
    if (body.kind === 'propose_scenario') {
      exact(body.scenario, ['given', 'when', 'then']);
      if (!body.scenario || !['given','when','then'].every(k => typeof body.scenario[k] === 'string' &&
        body.scenario[k].trim().length >= 3 && body.scenario[k].length <= 500)) fail(400, 'scenario_required');
      scenario = body.scenario;
    } else if (body.scenario !== undefined) fail(400, 'unexpected_scenario');
    return this.once(s, key, `contribution:${id}:${JSON.stringify(body)}`, () => {
      if (s.receipts.length >= s.budget) fail(409, 'session_complete');
      if (s.actions.has(`${id}:${body.kind}`)) fail(409, 'already_contributed');
      const run = s.runs.get(id);
      if (body.kind === 'practice_approve') {
        if (body.acknowledge_scope !== true) fail(400, 'scope_acknowledgement_required');
        if (!run || run.run_id !== body.run_id || run.run_sha256 !== body.run_sha256) fail(409, 'fresh_run_required');
        if (!run.all_candidate_passed) fail(409, 'checks_not_passed');
      }
      const payload = {schema: 'ecai.flow.receipt.v1', receipt_id: randomUUID(), session_id: s.id,
        mission_id: id, mission: b.mission, kind: body.kind, bundle_sha256: b.bundle_sha256,
        run_id: run?.run_id ?? null, run_sha256: run?.run_sha256 ?? null, note: body.note.trim(), scenario,
        status: 'recorded_for_practice', mode: 'sandbox', authority: 'none',
        policy_version: b.policy_version, created_at: new Date(this.now()).toISOString(),
        real_world_outcome: 'not_measured', signature: 'none'};
      const payload_json = JSON.stringify(payload);
      const receipt = {...payload, payload_json, receipt_sha256: sha(payload_json)};
      s.receipts.push(receipt); s.actions.add(`${id}:${body.kind}`);
      return {receipt, session: this.public(s)};
    });
  }
  receipt(token, id) {
    return this.session(token).receipts.find(r => r.receipt_id === id) ?? fail(404, 'receipt_not_found');
  }
}
