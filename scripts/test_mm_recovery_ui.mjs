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
  const context={state:{},showTopup:()=>{},diagnostics:()=>{},pill:()=>{},$:el,
    text:(id,v)=>{el(id).textContent=String(v??'—');},label:v=>String(v??'unknown').replaceAll('_',' '),
    workerView:w=>({title:w?.state||'Unknown',tone:'good'})};
  vm.createContext(context);
  vm.runInContext(source.slice(start,end),context);
  context.drawStatus({damage_maker:{state:'quoting',active_orders:3,failures:0},
    btc_refill:refill,monitor:{running:true,last_error:'none'},topup:{state:'idle'}});
  return el;
}
test('existing unresolved request still blocks',()=>{
  const e=render({state:'blocked',cleanup:'pending',pending_orders:[{}],reason:'awaiting_terminal_order_confirmation'});
  assert.equal(e('risk-banner').hidden,false);
  assert.match(e('risk-title').textContent,/blocked/);
});
test('quarantine remains amber when ready',()=>{
  const e=render({state:'treasury_ready',quarantined_order_count:1,quarantined_btc_hold:'0.00002'});
  assert.equal(e('risk-banner').hidden,false);
  assert.equal(e('refill-card').dataset.tone,'warning');
  assert.match(e('risk-text').textContent,/remain unverified/);
  assert.match(e('risk-text').textContent,/0.00002 BTC/);
  assert.match(e('risk-title').textContent,/unknown-order risk retained/);
});
test('quarantine remains visible while paused',()=>{
  const e=render({state:'paused',quarantined_order_count:1,quarantined_btc_hold:'0.00002'});
  assert.equal(e('risk-banner').hidden,false);
});
test('new evidence does not hide quarantine warning',()=>{
  const e=render({state:'blocked',reason:'recovery_order_reappeared',quarantined_order_count:1,quarantined_btc_hold:'0.00002'});
  assert.match(e('risk-title').textContent,/needs review/);
  assert.match(e('risk-text').textContent,/No cancellation or rejection has been inferred/);
});
test('ordinary ready state has no recovery banner',()=>{
  const e=render({state:'treasury_ready'});
  assert.equal(e('risk-banner').hidden,true);
});
