// Tokens stay in the host application's auth callback or cookies, never storage.
export class BridgeError extends Error {
  constructor(code, status = 0) { super(code); this.code = code; this.status = status; }
}
export class BridgeAPI {
  constructor({ fetchImpl = globalThis.fetch, authHeaders = async () => ({}) } = {}) {
    this.fetchImpl = fetchImpl; this.authHeaders = authHeaders;
    this.owner = null; this.generation = 0; this.abort = new AbortController();
  }
  reset() { this.abort.abort(); this.abort = new AbortController(); this.owner = null; this.generation++; }
  async call(path, { method = 'GET', body, key, signal } = {}) {
    if (!/^\/api\/(jabber|chat)\//.test(path) || path.includes('://')) throw new BridgeError('INVALID_PATH');
    const generation = this.generation;
    const headers = new Headers(await this.authHeaders());
    if (generation !== this.generation) throw new BridgeError('AUTH_CHANGED');
    headers.set('Accept', 'application/json');
    headers.set('X-Damage-CSRF', '1');
    if (this.owner) headers.set('X-Damage-Account', this.owner);
    if (body !== undefined) headers.set('Content-Type', 'application/json');
    if (key) headers.set('Idempotency-Key', key);
    const response = await this.fetchImpl(path, {
      method, credentials: 'same-origin', cache: 'no-store', headers,
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: signal ? AbortSignal.any([signal, this.abort.signal]) : this.abort.signal
    });
    let data;
    try { data = await response.json(); } catch { throw new BridgeError('INVALID_RESPONSE', response.status); }
    if (generation !== this.generation) throw new BridgeError('AUTH_CHANGED');
    if (!response.ok) {
      const code = data?.error?.code || `HTTP_${response.status}`;
      if (response.status === 401 || code === 'AUTH_CHANGED') this.reset();
      throw new BridgeError(code, response.status);
    }
    const owner = response.headers.get('x-damage-account') || data.owner;
    if (owner && this.owner && owner !== this.owner) { this.reset(); throw new BridgeError('AUTH_CHANGED'); }
    if (owner) this.owner = owner;
    return data;
  }
}
export const idempotencyKey = () => crypto.randomUUID();
export function isTerminal(status) { return ['completed', 'failed', 'unknown', 'cancelled'].includes(status); }
export function validateLocalpart(value) {
  return /^[a-z0-9][a-z0-9._-]{2,31}$/.test(value) &&
    !['admin', 'administrator', 'root', 'system', 'support', 'ecai', 'damagebdd', 'postmaster'].includes(value);
}
export function xmlEscape(value) {
  return String(value).replace(/[<>&"']/g, c => ({'<':'&lt;', '>':'&gt;', '&':'&amp;', '"':'&quot;', "'":'&apos;'}[c]));
}
export function bareJid(value) {
  const jid = String(value).trim();
  if (!/^[a-z0-9][a-z0-9._-]{2,31}@[a-z0-9.-]+$/.test(jid)) throw new BridgeError('INVALID_JID');
  return jid;
}
