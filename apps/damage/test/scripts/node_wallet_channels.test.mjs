import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
const root = new URL('../../', import.meta.url);
const read = path => readFile(new URL(path, root), 'utf8');
const source = await read('priv/static/js/node-wallet-channels.js');
const wallet = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`);
const {nat, sats, msats, percent, budget, channelModel, allocationModel} = wallet;
const healthy = {sources:{listfunds:{ok:true,data:{channels:[]}}}, balances:{onchain:{source_available:true,confirmed_spendable_sats:39969,reserved_sats:0,unconfirmed_sats:0,immature_sats:0}}};

test('strict integer amounts reject null, whitespace, floats, negative, exponent and unsafe numbers', () => {
  for (const v of [null,undefined,'',' ','1e3','12.5','-1',-1,0.1,NaN,Infinity,Number.MAX_SAFE_INTEGER+1,{},true]) assert.equal(nat(v),null, String(v));
  assert.equal(nat('2100000000000000000'),2100000000000000000n);
  assert.equal(nat(0),0n);
});
test('formatters preserve exact millisatoshi fractions', () => {
  assert.equal(msats('1501msat'),'1.501 sats'); assert.equal(nat('1501msat'),null);
  assert.equal(msats('1501'),'1.501 sats'); assert.equal(msats('1001'),'1.001 sats');
  assert.equal(msats('2100000000000000000'),'2,100,000,000,000,000 sats');
  assert.equal(sats(null),'Unknown'); assert.equal(sats(0),'0 sats');
});
test('percentages never fabricate zero for unknowns or divide by zero', () => {
  assert.equal(percent(60000,100000),60); assert.equal(percent(0,100000),0);
  for (const [p,t] of [[null,100],[1,null],[0,0],[120,100]]) assert.equal(percent(p,t),null);
});
test('the screenshot reserve leaves zero funding budget', () => {
  assert.deepEqual(budget(39969,50000,1000,10000),{known:true,max:0n,affordable:false});
});
test('25k holdback and 1k allowance leaves only 13,969 sats estimated, not guaranteed', () => {
  assert.deepEqual(budget(39969,25000,1000,10000),{known:true,max:13969n,affordable:true});
  assert.equal(budget(39969,25000,1000,20000).affordable,false);
  assert.equal(budget(39969,25000,1000,13969).affordable,true);
  assert.equal(budget(39969,25000,1000,13970).affordable,false);
});
test('missing funds and invalid fee allowance disable estimates', () => {
  for (const row of [[null,0,1000,10000],[39969,25000,0,10000],[39969,'1e3',1000,10000]]) {
    assert.equal(budget(...row).affordable,false); assert.equal(budget(...row).max,null);
  }
});
test('funding bounds do not silently round or accept fractional sats', () => {
  for (const amount of [0,545,'10000.5',16777216]) assert.equal(budget(100000000,0,1000,amount).affordable,false);
});
test('healthy empty channels are a known zero allocation', () => {
  const m = allocationModel(healthy);
  assert.equal(m.complete,true); assert.equal(m.local,0n); assert.equal(m.total,39969000n);
});
test('source failure is not an empty channel set', () => {
  const m = allocationModel({...healthy,sources:{listfunds:{ok:false}}});
  assert.equal(m.complete,false); assert.equal(m.available,null); assert.equal(m.local,null); assert.equal(m.total,null);
});
test('pending opening prevents an apparently reconciled aggregate and double counting', () => {
  const m = allocationModel({...healthy,sources:{listfunds:{ok:true,data:{channels:[{state:'CHANNELD_AWAITING_LOCKIN',our_amount_msat:10000000}]}}}});
  assert.equal(m.complete,false); assert.equal(m.total,null); assert.equal(m.available,39969000n);
});
test('remote capacity is not included in owned funds', () => {
  const m = allocationModel({...healthy,sources:{listfunds:{ok:true,data:{channels:[{state:'CHANNELD_NORMAL',our_amount_msat:60000000,amount_msat:100000000}]}}}});
  assert.equal(m.local,60000000n); assert.equal(m.total,99969000n);
});
test('local ownership and usable liquidity are independent', () => {
  const m = channelModel({state:'CHANNELD_NORMAL',peer_connected:true,total_msat:100000000,to_us_msat:60000000,spendable_msat:55000000,receivable_msat:35000000});
  assert.equal(m.localPercent,60); assert.equal(m.sendable,55000000n); assert.equal(m.receivable,35000000n);
});
test('offline channels retain ownership but not currently usable capacity', () => {
  const m = channelModel({state:'CHANNELD_NORMAL',peer_connected:false,total_msat:100000000,to_us_msat:60000000,spendable_msat:55000000});
  assert.equal(m.localPercent,60); assert.equal(m.sendable,0n); assert.equal(m.potentialSendable,55000000n);
});
test('missing active channel amounts remain unknown', () => {
  const m = channelModel({state:'CHANNELD_NORMAL',peer_connected:true});
  assert.equal(m.localPercent,null); assert.equal(m.sendable,null); assert.equal(m.receivable,null);
});
test('frontend and server routes align and legacy funding routes use review guard', async () => {
  const [admin,http,facade,cln] = await Promise.all(['src/damage_node_admin_http.erl','src/damage_node_wallet_http.erl','src/damage_cln.erl','src/cln.erl'].map(read));
  assert.match(source,/\/api\/node_admin\/best_peers\?amount_sats=/);
  for (const action of ['preview','connect','open']) assert.ok(http.includes(`/api/node_admin/wallet/channel/${action}`));
  assert.match(facade,/wallet_fundchannel\(A, B, C\) -> call\(wallet_fundchannel, \[A, B, C\]\)/);
  assert.match(cln,/\{wallet_fundchannel, NodeId, AmountSats, SafeOpts\}/);
  assert.match(admin,/State#\{action => wallet_channel_open\}/);
  assert.match(admin,/channel_review_required/);
});
test('unknown broadcasts retain intent and never automatically retry', async () => {
  assert.match(source,/retainPending\(\{\.\.\.intent.data/); assert.match(source,/sessionStorage.setItem/);
  const http = await read('src/damage_node_wallet_http.erl');
  assert.match(http,/claim_operation\(Key, channel_funding, Fingerprint\)/);
  assert.match(http,/channel_unknown\(Base\)/);
  assert.match(http,/global:trans\(Lock/);
  assert.equal((http.match(/damage_cln:wallet_fundchannel\(/g)||[]).length,1);
});
