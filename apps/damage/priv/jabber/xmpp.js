// Minimal RFC 7395 direct-message client. No MAM, roster, OMEMO or XEP-0198 claims.
import { BridgeError, bareJid, xmlEscape } from './api.js';
const FRAMING = 'urn:ietf:params:xml:ns:xmpp-framing';
const SASL = 'urn:ietf:params:xml:ns:xmpp-sasl';
const BIND = 'urn:ietf:params:xml:ns:xmpp-bind';
export class JabberSocket {
  constructor({ onMessage = () => {}, onStatus = () => {} } = {}) {
    this.onMessage = onMessage; this.onStatus = onStatus; this.socket = null;
    this.credential = null; this.phase = 'closed'; this.seen = new Set();
  }
  connect(session) {
    this.close();
    const url = new URL(session.websocket_url);
    if (url.protocol !== 'wss:' || url.username || url.password || url.search || url.hash) {
      throw new BridgeError('INSECURE_XMPP_ENDPOINT');
    }
    if (typeof session.token !== 'string' || session.token.length === 0 || session.token.length > 4096 ||
        !Number.isFinite(session.expires_at) || session.expires_at * 1000 <= Date.now() ||
        session.mechanism !== 'X-OAUTH2') throw new BridgeError('INVALID_XMPP_CREDENTIAL');
    this.jid = bareJid(session.jid); this.domain = this.jid.split('@')[1];
    this.credential = session.token; this.expiry = session.expires_at * 1000;
    this.phase = 'opening';
    const ws = this.socket = new WebSocket(url.href, 'xmpp');
    this.timer = setTimeout(() => this.close(), 15000);
    ws.onopen = () => {
      if (ws !== this.socket) return;
      if (ws.protocol !== 'xmpp') return this.close();
      this.openStream();
    };
    ws.onmessage = e => {
      if (ws !== this.socket) return;
      try { this.receive(e.data); } catch { this.onStatus('Protocol error'); this.close(); }
    };
    ws.onerror = () => { if (ws === this.socket) this.onStatus('Connection failed'); };
    ws.onclose = () => { if (ws === this.socket) this.close(); };
    this.onStatus('Connecting');
  }
  raw(xml) {
    if (this.socket?.readyState !== WebSocket.OPEN) throw new BridgeError('XMPP_NOT_CONNECTED');
    this.socket.send(xml);
  }
  openStream() { this.raw(`<open xmlns="${FRAMING}" to="${xmlEscape(this.domain)}" version="1.0"/>`); }
  receive(raw) {
    if (typeof raw !== 'string' || raw.length > 65536 || /<!DOCTYPE|<!ENTITY/i.test(raw)) throw new BridgeError('INVALID_STANZA');
    const doc = new DOMParser().parseFromString(raw, 'application/xml');
    if (doc.getElementsByTagName('parsererror').length) throw new BridgeError('INVALID_STANZA');
    const el = doc.documentElement;
    if (el.localName === 'close' || el.localName === 'error' || el.localName === 'failure') return this.close();
    if (el.localName === 'features') {
      if (this.phase === 'opening') {
        const mechanisms = [...el.getElementsByTagNameNS(SASL, 'mechanism')].map(x => x.textContent);
        if (!mechanisms.includes('X-OAUTH2')) throw new BridgeError('X_OAUTH2_NOT_AVAILABLE');
        // ejabberd's X-OAUTH2 mechanism uses NUL + bare JID + NUL + token.
        const bytes = new TextEncoder().encode(`\0${this.jid}\0${this.credential}`);
        const payload = btoa(String.fromCharCode(...bytes));
        this.phase = 'authenticating';
        this.raw(`<auth xmlns="${SASL}" mechanism="X-OAUTH2">${payload}</auth>`);
        this.credential = null;
      } else if (this.phase === 'authenticated') {
        if (!el.getElementsByTagNameNS(BIND, 'bind').length) throw new BridgeError('BIND_NOT_AVAILABLE');
        this.bindId = `bind-${crypto.randomUUID()}`;
        this.phase = 'binding';
        this.raw(`<iq xmlns="jabber:client" type="set" id="${this.bindId}"><bind xmlns="${BIND}"><resource>damage-${crypto.randomUUID()}</resource></bind></iq>`);
      }
      return;
    }
    if (el.localName === 'success' && el.namespaceURI === SASL && this.phase === 'authenticating') {
      this.phase = 'authenticated'; this.openStream(); return;
    }
    if (el.localName === 'iq' && el.getAttribute('id') === this.bindId && this.phase === 'binding') {
      if (el.getAttribute('type') !== 'result') throw new BridgeError('BIND_FAILED');
      const jid = el.getElementsByTagNameNS(BIND, 'jid')[0]?.textContent;
      if (!jid || jid.split('/')[0] !== this.jid) throw new BridgeError('IDENTITY_MISMATCH');
      this.phase = 'ready'; clearTimeout(this.timer);
      this.timer = setTimeout(() => this.close(), Math.max(0, this.expiry - Date.now()));
      this.raw('<presence xmlns="jabber:client"/>'); this.onStatus(`Connected as ${this.jid}`); return;
    }
    if (el.localName === 'message' && el.namespaceURI === 'jabber:client' && this.phase === 'ready') {
      const body = [...el.children].find(x => x.localName === 'body' && x.namespaceURI === 'jabber:client');
      const from = el.getAttribute('from') || '';
      const id = el.getAttribute('id');
      if (!body || !from || !['chat', 'normal', null].includes(el.getAttribute('type'))) return;
      const key = id ? `${from}\0${id}` : null;
      if (key && this.seen.has(key)) return;
      if (key) this.seen.add(key);
      if (this.seen.size > 256) this.seen.delete(this.seen.values().next().value);
      this.onMessage(from, body.textContent.slice(0, 8192));
    }
  }
  send(to, body) {
    if (this.phase !== 'ready' || Date.now() >= this.expiry) throw new BridgeError('XMPP_NOT_CONNECTED');
    if (!body.trim() || new TextEncoder().encode(body).length > 8192) throw new BridgeError('MESSAGE_TOO_LARGE');
    this.raw(`<message xmlns="jabber:client" to="${xmlEscape(bareJid(to))}" type="chat" id="${crypto.randomUUID()}"><body>${xmlEscape(body)}</body></message>`);
  }
  close() {
    clearTimeout(this.timer); this.credential = null; this.phase = 'closed';
    const ws = this.socket; this.socket = null;
    if (ws) { ws.onclose = null; ws.onmessage = null; ws.onerror = null; ws.close(); }
    this.seen.clear(); this.onStatus('Disconnected');
  }
}
