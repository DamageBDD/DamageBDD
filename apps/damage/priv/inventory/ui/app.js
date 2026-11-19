const $ = id => document.getElementById(id);
let token = '';
let busy = false;
const pretty = value => JSON.stringify(value, null, 2);
function message(text, error = false) { $('message').textContent = text; $('message').className = error ? 'error' : ''; }
async function api(operation, body) {
  if (!token) throw new Error('Enter your DamageBDD bearer token first.');
  const response = await fetch('/api/inventory/' + operation, {
    method: body === undefined ? 'GET' : 'POST', cache: 'no-store', credentials: 'omit',
    headers: { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' },
    ...(body === undefined ? {} : { body: JSON.stringify(body) })
  });
  const data = await response.json();
  if (!response.ok || data.ok !== true) throw new Error(data.error || 'Request failed.');
  return data.result;
}
async function run(action) {
  if (busy) return;
  busy = true; message('Working…');
  try { await action(); message('Done.'); }
  catch (e) { message(e.message, true); }
  finally { busy = false; }
}
async function load() { render(await api('status')); }
function render(state) {
  if (document.activeElement !== $('policy')) $('policy').value = pretty(state.policy);
  $('summary').textContent = pretty({ owner: state.owner, revision: state.revision,
    live_enabled: state.live_enabled, auto_enabled: state.auto_enabled,
    paused: state.paused, halted: state.halted,
    coinstore_connected: state.coinstore_connected, nwc_connected: state.nwc_connected,
    managed_maker_symbols: state.managed_maker_symbols, snapshot: state.snapshot, usage: state.usage });
  $('audit').textContent = pretty(state.audit);
  $('actions').replaceChildren();
  for (const a of state.actions) {
    const card = document.createElement('article'), heading = document.createElement('h3'), details = document.createElement('pre');
    heading.textContent = a.kind.toUpperCase() + ' · ' + a.state;
    details.textContent = pretty(a); card.append(heading, details);
    const button = (label, fn) => { const b = document.createElement('button'); b.textContent = label; b.onclick = () => run(async () => { await fn(); await load(); }); card.append(b); };
    if (a.state === 'proposed') {
      button('Approve and execute exactly this proposal', async () => {
        if (!confirm('Execute this exact ' + a.kind + ' proposal with real funds?\n\n' + pretty(a.details))) return;
        let ack = false;
        if (a.kind === 'funding') {
          ack = confirm('I verified the external provider quote pays the displayed Coinstore address, and configured wallet-side spending/fee limits. Payment cannot be reversed. Continue?');
          if (!ack) return;
        }
        await api('execute', { id: a.id, digest: a.digest, approve: true, acknowledge_external_route: ack });
      });
      button('Reject proposal', () => api('cancel',{id:a.id}));
    }
    if (['submitted','unknown','cancel_pending','paid_awaiting_deposit'].includes(a.state)) {
      button('Reconcile (never resubmit)', () => api('reconcile',{id:a.id}));
      if (a.kind === 'trade') button('Request cancellation of this order', () => api('cancel',{id:a.id}));
    }
    if (a.state === 'paid_awaiting_deposit') button('Match confirmed BTC deposit', async () => {
      const tx_id = prompt('BTC transaction ID supplied by the provider:'); if (!tx_id) return;
      const deposit_id = prompt('Coinstore deposit record ID:'); if (!deposit_id) return;
      await api('settlement',{id:a.id,tx_id,deposit_id});
    });
    $('actions').append(card);
  }
}
$('load').onclick = () => run(async () => { token = $('token').value.trim(); $('token').value = ''; await load(); });
$('forget').onclick = () => { token = ''; for (const id of ['token','api_key','api_secret','nwc_uri','invoice']) $(id).value=''; $('summary').textContent='Session forgotten.'; $('actions').replaceChildren(); $('audit').textContent=''; message('Session forgotten. Revoke the token in your account if needed.'); };
$('save_credentials').onclick = () => run(async () => {
  const body = {};
  for (const id of ['api_key','api_secret','nwc_uri']) if ($(id).value.trim()) body[id]=$(id).value.trim();
  try { await api('credentials',body); } finally { for (const id of ['api_key','api_secret','nwc_uri']) $(id).value=''; }
  await load();
});
$('disconnect_exchange').onclick=()=>run(async()=>{await api('credentials',{disconnect_coinstore:true});await load();});
$('disconnect_wallet').onclick=()=>run(async()=>{await api('credentials',{disconnect_nwc:true});await load();});
$('save_policy').onclick=()=>run(async()=>{const p=JSON.parse($('policy').value);if (p.mode==='auto' && !confirm('Enable capped automatic BTC-to-USDT replenishment?'))return;render(await api('policy',p));});
$('pause').onclick=()=>run(async()=>render(await api('pause',{paused:true})));
$('resume').onclick=()=>run(async()=>render(await api('pause',{paused:false})));
$('refresh').onclick=()=>run(async()=>render(await api('refresh',{})));
$('suggest').onclick=()=>run(async()=>{const result=await api('suggest',{});await load();if(result.reason)$('summary').textContent+='\n'+result.reason;});
$('propose').onclick=()=>run(async()=>{await api('propose',{symbol:$('symbol').value.trim(),side:$('side').value,price:$('price').value.trim(),quantity:$('quantity').value.trim()});await load();});
$('funding').onclick=()=>run(async()=>{const b={};for(const id of ['route_id','invoice','expected_btc','provider_reference'])b[id]=$(id).value.trim();await api('funding',b);$('invoice').value='';await load();});
