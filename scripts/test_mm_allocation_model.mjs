import test from 'node:test';
import assert from 'node:assert/strict';
import { amountSats, btcText, satsText, draft, geometry, workerView, balanceFresh } from '../apps/damage/priv/ui/treasury-allocation/model.js';
const cap = { input_capacity_sats: '500000', percentage_base_sats: '499000' };
const req = { unit: 'sats', amount: '250000', max_fee_sats: '1000', max_fee_bps: '50' };
test('sats, BTC and exact fractional percentages', () => {
  assert.equal(amountSats('sats', '250000', 0n), 250000n);
  assert.equal(amountSats('btc', '0.0025', 0n), 250000n);
  assert.equal(amountSats('percent', '12.5', 499000n), 62375n);
  assert.equal(btcText('1'), '0.00000001');
  assert.equal(satsText('250000'), '250,000 sats');
});
test('invalid, floating, negative and sub-sat amounts reject', () => {
  for (const s of ['1e4', '-1', 'NaN', '1.5']) assert.throws(() => amountSats('sats', s, 0n));
  for (const s of ['0.000000001', '1e-8', '0']) assert.throws(() => amountSats('btc', s, 0n));
  for (const s of ['0', '100.1', '-5']) assert.throws(() => amountSats('percent', s, 499000n));
});
test('absolute and percentage fee ceilings, no rounding overspend', () => {
  const d = draft(req, cap); assert.equal(d.fee, 1000n); assert.equal(d.remaining, 249000n);
  assert.equal(draft({ ...req, amount: '100000' }, cap).fee, 500n);
  assert.throws(() => draft({ ...req, amount: '500000' }, cap));
  assert.throws(() => draft({ ...req, amount: '1' }, cap));
  assert.throws(() => draft({ ...req, max_fee_bps: '10001' }, cap));
});
test('blocked beats enabled or running and no balance inference', () => {
  assert.equal(workerView({ state: 'blocked', enabled: false }).title, 'Paused · blocked');
  assert.equal(workerView({ state: 'quoting', enabled: true, cleanup: 'pending' }).tone, 'warning');
  assert.equal(workerView({ state: 'quoting', enabled: true }).tone, 'good');
  assert.equal(workerView({ state: 'not_running' }).tone, 'neutral');
});
test('stale and missing balances cannot authorize draft preparation', () => {
  assert.equal(balanceFresh(null), false);
  assert.equal(balanceFresh({ state: 'ready', allocation_eligible: true, age_ms: 20 }, 20), true);
  assert.equal(balanceFresh({ state: 'stale', allocation_eligible: false, age_ms: 0 }), false);
  assert.equal(balanceFresh({ state: 'ready', allocation_eligible: true, age_ms: 59000 }, 2000), false);
});
test('chart geometry only; zero capacity is not infinite', () => {
  assert.equal(geometry('100', '0'), 0); assert.equal(geometry('250', '1000'), 25);
  assert.equal(geometry('2000', '1000'), 100);
});
test('10000 deterministic allocation cases remain within input capacity', () => {
  let seed = 92831n;
  for (let i = 0; i < 10000; ++i) {
    seed = (seed * 48271n) % 2147483647n;
    const input = 100000n + seed * 10000n, absolute = 1000n;
    const c = { input_capacity_sats: String(input), percentage_base_sats: String(input - absolute) };
    const pct = `${1 + Number(seed % 99n)}`;
    const d = draft({ ...req, unit: 'percent', amount: pct }, c);
    assert.ok(d.amount > 0n && d.fee > 0n && d.amount + d.fee <= input);
    assert.equal(d.amount + d.fee + d.remaining, input);
    assert.ok(d.fee <= absolute && d.fee <= d.amount * 50n / 10000n);
  }
});
