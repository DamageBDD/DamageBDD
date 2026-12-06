import { BridgeAPI, idempotencyKey, isTerminal, validateLocalpart, BridgeError } from './api.js';
import { JabberSocket } from './xmpp.js';
const asset = name => new URL(name, import.meta.url).href;
function element(tag, attrs = {}, text) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(attrs)) node.setAttribute(key, value);
  if (text !== undefined) node.textContent = text;
  return node;
}
export class DamageChatBubble extends HTMLElement {
  constructor() {
    super(); this.attachShadow({ mode: 'open' }); this.api = new BridgeAPI();
    this.generation = 0; this.conversation = null; this.session = null; this.intent = null;
    this.renderedRequests = new Set();
  }
  configure({ authHeaders, signTransaction } = {}) {
    this.reset();
    if (authHeaders) this.api.authHeaders = authHeaders;
    this.signTransaction = signTransaction;
  }
  connectedCallback() {
    if (this.built) return; this.built = true;
    const css = element('link', { rel: 'stylesheet', href: asset('bubble.css') });
    this.toggle = element('button', { class: 'bubble', 'aria-expanded': 'false', 'aria-controls': 'panel' }, 'DamageBDD + ECAI');
    this.panel = element('section', { id: 'panel', role: 'dialog', 'aria-label': 'DamageBDD chat', hidden: '' });
    const title = element('header', {}, 'DamageBDD + ECAI');
    const close = element('button', { 'aria-label': 'Close chat', class: 'close' }, '×');
    close.onclick = () => this.open(false); title.append(close);
    const tabs = element('nav', { 'aria-label': 'Chat sections' });
    this.views = {};
    for (const name of ['ECAI', 'Messages', 'Account']) {
      const button = element('button', { type: 'button' }, name);
      button.onclick = () => { for (const [k, v] of Object.entries(this.views)) v.hidden = k !== name; };
      tabs.append(button); this.views[name] = element('div', { class: 'view' }); this.views[name].hidden = name !== 'ECAI';
    }
    this.status = element('p', { role: 'status', class: 'status' }, 'Sign in to DamageBDD to begin.');
    this.panel.append(title, tabs, this.status, ...Object.values(this.views));
    this.shadowRoot.append(css, this.toggle, this.panel);
    this.buildAI(); this.buildMessages(); this.buildAccount();
    this.toggle.onclick = () => this.open(this.panel.hidden);
    this.panel.addEventListener('keydown', e => { if (e.key === 'Escape') { e.preventDefault(); this.open(false); } });
    this.onAuthChanged = () => this.reset();
    window.addEventListener('damage-jabber-auth-changed', this.onAuthChanged);
  }
  disconnectedCallback() { window.removeEventListener('damage-jabber-auth-changed', this.onAuthChanged); this.reset(); }
  reset() {
    this.generation++; this.api.reset(); this.xmpp?.close(); this.session = null;
    this.conversation = null; this.intent = null; this.pendingMessage = null; this.pendingIntent = null;
    this.account = null; this.pendingRequest = null; this.renderedRequests = new Set();
    this.mode?.replaceChildren(); this.indexes?.replaceChildren();
    if (this.remote) this.remote.checked = false;
    if (this.intentStatus) this.intentStatus.textContent = '';
    if (this.messageStatus) this.messageStatus.textContent = 'Disconnected';
    this.log?.replaceChildren(); this.messagesLog?.replaceChildren(); this.sourceList?.replaceChildren();
    if (this.prompt) this.prompt.value = '';
    if (this.to) this.to.value = '';
    if (this.messageText) this.messageText.value = '';
    if (this.unsigned) this.unsigned.value = '';
    if (this.signed) this.signed.value = '';
    if (this.name) this.name.value = '';
    if (this.accountStatus) this.accountStatus.textContent = 'Sign in and refresh to load the account.';
    if (this.status) this.status.textContent = 'Session changed. Sign in and refresh.';
  }
  async run(fn) {
    try { await fn(); } catch (error) {
      if (error.code === 'AUTH_CHANGED' || error.status === 401) this.reset();
      if (error.name !== 'AbortError') this.status.textContent = error.code || 'The operation failed. No success was confirmed.';
    }
  }
  open(show) {
    this.panel.hidden = !show; this.toggle.setAttribute('aria-expanded', String(show));
    if (show) { this.panel.querySelector('button').focus(); this.run(() => this.refresh()); }
    else this.toggle.focus();
  }
  async refresh() {
    const caps = await this.api.call('/api/chat/capabilities');
    this.status.textContent = caps.modes.length ? 'Ready. AI actions are disabled.' : 'No AI mode is currently available for this account.';
    this.mode.replaceChildren(...caps.modes.map(x => element('option', { value: x }, x)));
    this.indexes.replaceChildren(...caps.allowed_index_ids.map(x => element('option', { value: x }, x)));
    this.conversation = null;
    await this.refreshAccount();
  }
  async refreshAccount() {
    try {
      this.account = await this.api.call('/api/jabber/account');
      this.accountStatus.textContent = `${this.account.jid} · ${this.account.lifecycle} · ${this.account.chain_status} · ${this.account.sync_status}`;
    } catch (e) {
      if (e.status === 404) { this.account = null; this.accountStatus.textContent = 'No Jabber account registered.'; }
      else throw e;
    }
  }
  appendLog(log, who, text) {
    const entry = element('article'); entry.append(element('strong', {}, who), element('p', {}, text));
    log.append(entry); while (log.childNodes.length > 100) log.firstChild.remove();
    log.scrollTop = log.scrollHeight;
  }
  buildAI() {
    const view = this.views.ECAI;
    this.mode = element('select', { 'aria-label': 'AI mode' });
    this.indexes = element('select', { multiple: '', 'aria-label': 'Authorised knowledge indexes' });
    this.mode.onchange = this.indexes.onchange = () => { this.conversation = null; };
    this.log = element('div', { class: 'log', role: 'log', 'aria-live': 'polite' });
    this.sourceList = element('div', { class: 'sources' });
    this.prompt = element('textarea', { rows: '3', maxlength: '8000', placeholder: 'Ask ECAI…', 'aria-label': 'Question' });
    this.remote = element('input', { type: 'checkbox' });
    const consent = element('label'); consent.append(this.remote, document.createTextNode(' Allow this request to use the configured remote AI service.'));
    const send = element('button', { type: 'button' }, 'Send');
    send.onclick = () => this.run(async () => {
      send.disabled = true;
      try { await this.sendAI(); } finally { send.disabled = false; }
    });
    const check = element('button', { type: 'button' }, 'Check pending reply');
    check.onclick = () => this.run(() => this.pendingRequest ? this.poll(this.pendingRequest) : Promise.resolve());
    view.append(element('p', {}, 'Select knowledge indexes for Knowledge or Hybrid. Sources are evidence, not a guarantee that generated text is correct.'),
      this.mode, this.indexes, this.log, this.sourceList, this.prompt, consent, send, check);
  }
  async sendAI() {
    const text = this.prompt.value.trim();
    if (!text || new TextEncoder().encode(text).length > 8192) throw new BridgeError('INVALID_MESSAGE');
    const generation = this.generation;
    if (!this.conversation) {
      this.conversation = await this.api.call('/api/chat/conversations', {
        method: 'POST', key: idempotencyKey(),
        body: { mode: this.mode.value, index_ids: [...this.indexes.selectedOptions].map(x => x.value) }
      });
    }
    const body = { text, allow_remote: this.remote.checked };
    const fingerprint = JSON.stringify([this.conversation.conversation_id, body]);
    if (this.pendingMessage?.fingerprint !== fingerprint) this.pendingMessage = { fingerprint, key: idempotencyKey() };
    const request = await this.api.call(`/api/chat/conversations/${encodeURIComponent(this.conversation.conversation_id)}/messages`,
      { method: 'POST', key: this.pendingMessage.key, body });
    if (generation !== this.generation) return;
    this.appendLog(this.log, 'You', text); this.prompt.value = ''; this.pendingMessage = null;
    this.pendingRequest = request.request_id;
    await this.poll(request.request_id);
  }
  async poll(id) {
    const generation = this.generation;
    for (let i = 0; i < 24; i++) {
      const r = await this.api.call(`/api/chat/requests/${encodeURIComponent(id)}`);
      if (generation !== this.generation) return;
      this.status.textContent = `ECAI: ${r.status}`;
      if (isTerminal(r.status)) {
        this.pendingRequest = null;
        if (r.result && !this.renderedRequests.has(id)) {
          this.renderedRequests.add(id);
          this.appendLog(this.log, r.result.answer_type, r.result.text);
          this.sourceList.replaceChildren(...r.result.sources.map(s => {
            const item = element('details'); item.append(element('summary', {}, `${s.title} · ${s.source_id}`), element('p', {}, s.excerpt)); return item;
          }));
        } else this.status.textContent = r.error?.code || r.status;
        return;
      }
      await new Promise(resolve => setTimeout(resolve, 2000));
      if (generation !== this.generation) return;
    }
    this.status.textContent = 'The request is still pending. Use “Check pending reply”; do not submit it again.';
  }
  buildAccount() {
    const view = this.views.Account;
    this.accountStatus = element('p', {}, 'Not loaded.');
    const refresh = element('button', {}, 'Refresh'); refresh.onclick = () => this.run(() => this.refresh());
    this.name = element('input', { placeholder: 'Jabber username', maxlength: '32', 'aria-label': 'Jabber username', autocomplete: 'off' });
    const register = element('button', {}, 'Prepare registration');
    register.onclick = () => this.run(async () => {
      if (!validateLocalpart(this.name.value)) throw new BridgeError('INVALID_LOCALPART');
      if (!confirm('This registration publicly links your wallet address to your Jabber username. Continue?')) return;
      await this.prepare('/api/jabber/registrations', { localpart: this.name.value });
    });
    view.append(this.accountStatus, refresh, this.name, register);
    for (const [action, label] of [['suspend', 'Suspend'], ['resume', 'Resume'], ['rotate_credentials', 'Revoke credentials'], ['revoke', 'Revoke account']]) {
      const b = element('button', {}, label);
      b.onclick = () => this.run(async () => {
        if (!this.account) throw new BridgeError('ACCOUNT_NOT_READY');
        if (!confirm(`${label} for ${this.account.jid}?${action === 'revoke' ? ' The name cannot be registered again.' : ''}`)) return;
        await this.prepare('/api/jabber/account/intents', { action, expected_revision: this.account.revision });
      }); view.append(b);
    }
    this.intentStatus = element('p');
    this.unsigned = element('textarea', { readonly: '', rows: '2', 'aria-label': 'Unsigned transaction', placeholder: 'Unsigned transaction' });
    this.signed = element('textarea', { rows: '2', 'aria-label': 'Signed transaction', placeholder: 'Paste the signed tx_… transaction, not a private key' });
    const sign = element('button', {}, 'Sign with connected wallet');
    sign.onclick = () => this.run(async () => {
      if (!this.intent?.unsigned_tx) throw new BridgeError('NO_INTENT');
      if (!this.signTransaction) throw new BridgeError('WALLET_ADAPTER_NOT_CONNECTED');
      const generation = this.generation; const intent = this.intent;
      const signed = await this.signTransaction(intent.unsigned_tx, { networkId: intent.network_id, owner: intent.owner });
      if (generation !== this.generation || intent !== this.intent) return;
      if (typeof signed !== 'string' || !signed.startsWith('tx_')) throw new BridgeError('INVALID_SIGNED_TRANSACTION');
      this.signed.value = signed;
    });
    const submit = element('button', {}, 'Submit signed transaction');
    submit.onclick = () => this.run(async () => {
      if (!this.intent || !this.signed.value.startsWith('tx_')) throw new BridgeError('SIGNED_TRANSACTION_REQUIRED');
      const result = await this.api.call('/api/jabber/transactions', { method: 'POST',
        body: { intent_id: this.intent.intent_id, signed_tx: this.signed.value.trim() } });
      this.signed.value = ''; this.intentStatus.textContent = `${result.status}. Account readiness is shown separately after chain confirmation and synchronisation.`;
    });
    view.append(this.intentStatus, this.unsigned, sign, this.signed, submit);
  }
  async prepare(path, body) {
    const fingerprint = JSON.stringify([path, body]);
    if (this.pendingIntent?.fingerprint !== fingerprint) this.pendingIntent = { fingerprint, key: idempotencyKey() };
    this.intent = await this.api.call(path, { method: 'POST', key: this.pendingIntent.key, body });
    this.unsigned.value = this.intent.unsigned_tx || '';
    this.signed.value = '';
    this.intentStatus.textContent = `${this.intent.status} · ${this.intent.network_id} · ${this.intent.contract_id}`;
  }
  buildMessages() {
    const view = this.views.Messages;
    this.messageStatus = element('p', {}, 'Disconnected');
    this.messagesLog = element('div', { class: 'log', role: 'log', 'aria-live': 'polite' });
    this.xmpp = new JabberSocket({
      onStatus: text => this.messageStatus.textContent = text,
      onMessage: (from, text) => this.appendLog(this.messagesLog, from, text)
    });
    const connect = element('button', {}, 'Connect Jabber');
    connect.onclick = () => this.run(async () => {
      if (this.session) {
        await this.api.call(`/api/jabber/sessions/${encodeURIComponent(this.session.session_id)}`, { method: 'DELETE' });
        this.xmpp.close(); this.session = null;
      }
      this.session = await this.api.call('/api/jabber/sessions', { method: 'POST', key: idempotencyKey(), body: {} });
      this.xmpp.connect(this.session); delete this.session.token;
    });
    const disconnect = element('button', {}, 'Disconnect and revoke');
    disconnect.onclick = () => this.run(async () => {
      this.xmpp.close();
      if (this.session) await this.api.call(`/api/jabber/sessions/${encodeURIComponent(this.session.session_id)}`, { method: 'DELETE' });
      this.session = null;
    });
    this.to = element('input', { placeholder: 'recipient@chat.example.org', 'aria-label': 'Recipient JID' });
    this.messageText = element('textarea', { rows: '2', maxlength: '8000', 'aria-label': 'Jabber message' });
    const send = element('button', {}, 'Send message');
    send.onclick = () => this.run(async () => {
      // Revalidate the DamageBDD session before sending on an existing XMPP connection.
      await this.api.call('/api/jabber/account');
      this.xmpp.send(this.to.value, this.messageText.value);
      this.appendLog(this.messagesLog, `You → ${this.to.value}`, this.messageText.value); this.messageText.value = '';
    });
    view.append(element('p', {}, 'Direct XMPP messages are not sent to ECAI. This client does not provide end-to-end encryption or archived-message recovery.'),
      this.messageStatus, connect, disconnect, this.messagesLog, this.to, this.messageText, send);
  }
}
if (!customElements.get('damage-chat-bubble')) customElements.define('damage-chat-bubble', DamageChatBubble);
export function mountDamageChat(options = {}) {
  let bubble = document.querySelector('damage-chat-bubble');
  if (!bubble) { bubble = document.createElement('damage-chat-bubble'); document.body.append(bubble); }
  bubble.configure(options); return bubble;
}
