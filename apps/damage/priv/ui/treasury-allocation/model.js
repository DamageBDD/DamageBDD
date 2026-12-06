// Exact money arithmetic. Number conversion is used only for chart geometry.
export const TERMINAL = new Set(['idle', 'credited', 'discarded']);
export const PENDING_CREDIT = new Set(['broadcast_pending', 'broadcast_unknown', 'awaiting_exchange_deposit']);
export const DISCARDABLE = new Set(['prepared', 'prepared_unverified', 'discard_pending']);
const MAX_SATS = 2100000000000000n;
export function uint(value) {
  const s = String(value ?? '').trim();
  if (!/^[0-9]{1,19}$/.test(s)) throw new Error('Use a non-negative whole number.');
  return BigInt(s);
}
export function decimalRatio(value, places = 18) {
  const s = String(value ?? '').trim();
  if (s.length > 40 || !/^[0-9]+(?:\.[0-9]+)?$/.test(s)) throw new Error('Use an exact decimal, not scientific notation.');
  const [whole, fraction = ''] = s.split('.');
  if (fraction.length > places) throw new Error(`Use no more than ${places} decimal places.`);
  return [BigInt(whole + fraction), 10n ** BigInt(fraction.length)];
}
export function amountSats(unit, value, base) {
  let n;
  if (unit === 'sats') n = uint(value);
  else if (unit === 'btc') {
    const [v, d] = decimalRatio(value, 8); n = v * 100000000n / d;
  } else if (unit === 'percent') {
    const [v, d] = decimalRatio(value);
    if (v <= 0n || v > 100n * d) throw new Error('Choose a percentage above 0 and no greater than 100.');
    n = uint(base) * v / (100n * d);
  } else throw new Error('Select sats, BTC or percent.');
  if (n <= 0n) throw new Error('Choose an amount of at least one satoshi.');
  if (n > MAX_SATS) throw new Error('Amount is out of range.');
  return n;
}
export function btcText(value) {
  if (value == null) return '—';
  const n = uint(value);
  return `${n / 100000000n}.${(n % 100000000n).toString().padStart(8, '0')}`;
}
export function satsText(value) {
  if (value == null) return '—';
  return `${uint(value).toString().replace(/\B(?=(\d{3})+(?!\d))/g, ',')} sats`;
}
export function percentText(n, total) {
  const d = uint(total);
  if (d === 0n) return '0%';
  const tenths = uint(n) * 1000n / d;
  return `${tenths / 10n}${tenths % 10n ? `.${tenths % 10n}` : ''}%`;
}
export function geometry(n, total) {
  const d = uint(total); if (d === 0n) return 0;
  return Math.min(100, Number(uint(n) * 100000n / d) / 1000);
}
export function draft(request, capacity) {
  const input = uint(capacity.input_capacity_sats), base = uint(capacity.percentage_base_sats);
  const amount = amountSats(request.unit, request.amount, base);
  const absolute = uint(request.max_fee_sats), bps = uint(request.max_fee_bps);
  if (absolute < 1n || absolute > 10000000n || bps < 1n || bps > 10000n) throw new Error('Fee limits are out of range.');
  const share = amount * bps / 10000n, fee = share < absolute ? share : absolute;
  if (fee < 1n) throw new Error('The fee ceiling rounds below one satoshi.');
  if (amount + fee > input) throw new Error('Amount plus fee allowance exceeds allocatable inputs. Reduce the amount or inspect the reserve/output layout.');
  return { amount, fee, remaining: input - amount - fee, input, base };
}
export function workerView(w) {
  if (!w || typeof w !== 'object') return { title: 'Unavailable', tone: 'neutral' };
  if (w.state === 'blocked' || w.cleanup === 'pending') return { title: w.enabled === false ? 'Paused · blocked' : 'Blocked', tone: 'warning' };
  if (w.enabled === false) return { title: 'Paused', tone: 'neutral' };
  if (w.state === 'quoting') return { title: 'Quoting', tone: 'good' };
  if (w.state === 'refilling') return { title: 'Refilling', tone: 'good' };
  if (w.state === 'treasury_ready') return { title: 'Treasury ready', tone: 'good' };
  if (w.state === 'refill_waiting') return { title: 'Waiting', tone: 'neutral' };
  return { title: String(w.state || 'unavailable').replaceAll('_', ' '), tone: 'neutral' };
}
export function balanceFresh(balance, elapsedMs = 0) {
  return balance?.state === 'ready' && balance.allocation_eligible === true &&
    Number.isFinite(balance.age_ms) && balance.age_ms >= 0 &&
    balance.age_ms + Math.max(0, elapsedMs) <= (balance.max_age_ms || 60000);
}

// Request IDs are idempotency identifiers, never authentication credentials.
// randomUUID is secure-context-only; getRandomValues is also available on
// HTTP development origins. Never fall back to a clock or Math.random.
export function newRequestId(cryptoSource = globalThis.crypto) {
  if (typeof cryptoSource?.randomUUID === 'function') {
    try { return cryptoSource.randomUUID(); } catch { /* Try the strong RNG. */ }
  }
  if (typeof cryptoSource?.getRandomValues !== 'function') {
    throw new Error('secure_random_unavailable');
  }
  const bytes = new Uint8Array(16);
  try { cryptoSource.getRandomValues(bytes); }
  catch { throw new Error('secure_random_unavailable'); }
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('');
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}
