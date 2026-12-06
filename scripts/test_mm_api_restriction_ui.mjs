import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
const source=fs.readFileSync('apps/damage/priv/ui/treasury-allocation/app.js','utf8');
const start=source.indexOf('function drawStatus(s) {');
const end=source.indexOf('\nfunction diagnostics()',start);
assert.ok(start>=0 && end>start);
function render(refill) {
  const elements=new Map();
  const el=id=>{if(!elements.has(id)) elements.set(id,{dataset:{},hidden:false});return elements.get(id);};
  const ctx={state:{},showTopup:()=>{},diagnostics:()=>{},pill:()=>{},$:el,
    text:(id,v)=>{el(id).textContent=String(v??'—');},label:v=>String(v??'unknown').replaceAll('_',' '),
    workerView:w=>({title:w?.state||'Unknown',tone:'good'})};
  vm.createContext(ctx);vm.runInContext(source.slice(start,end),ctx);
  ctx.drawStatus({damage_maker:{state:'quoting',active_orders:3,failures:0},
    btc_refill:refill,monitor:{running:true,last_error:'none'},topup:{state:'idle'}});
  return el;
}
const refused={enabled:false,state:'paused',active_orders:0,cleanup:'confirmed',
  api_trading:{state:'denied',code:'3130'},pending_orders:[]};
test('paused venue refusal is visible, not called unknown',()=>{
  const e=render(refused);
  assert.equal(e('refill-state').textContent,'API trading unavailable');
  assert.equal(e('risk-banner').hidden,false);
  assert.match(e('risk-title').textContent,/Coinstore rejected BTCUSDT/);
  assert.match(e('refill-meta').textContent,/0 unresolved orders/);
  assert.match(e('funding-note').textContent,/cannot remove an exchange API restriction/);
});
test('quarantined legacy is retained but not mistaken for new refusal',()=>{
  const e=render({...refused,quarantined_order_count:1,quarantined_btc_hold:'0.00002'});
  assert.match(e('risk-title').textContent,/rejected BTCUSDT/);
  assert.match(e('risk-text').textContent,/separate legacy hold of 0.00002 BTC/);
  assert.match(e('risk-text').textContent,/outcome is still unknown/);
});
test('acknowledgement alone is not presented as enabled trading',()=>{
  const e=render({...refused,api_trading:{state:'operator_acknowledged'}});
  assert.notEqual(e('refill-state').textContent,'API trading unavailable');
  assert.equal(e('refill-state').textContent,'paused');
});
test('unresolved submissions stay blocked',()=>{
  const e=render({state:'blocked',cleanup:'pending',pending_orders:[{}],reason:'awaiting_terminal_order_confirmation'});
  assert.match(e('risk-title').textContent,/blocked/);
  assert.match(e('risk-text').textContent,/1 unresolved submission/);
});
test('DAMAGE status is not changed by BTC restriction',()=>{
  const e=render(refused);
  assert.equal(e('maker-state').textContent,'quoting');
  assert.equal(e('maker-meta').textContent,'3 strategy orders · 0 failures');
});
