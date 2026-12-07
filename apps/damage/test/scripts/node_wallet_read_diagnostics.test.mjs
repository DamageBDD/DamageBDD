import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
const root = new URL('../../', import.meta.url);
const read = p => readFile(new URL(p, root), 'utf8');
const moduleFrom = async p => import(`data:text/javascript;base64,${Buffer.from(await read(p)).toString('base64')}`);
const {sourceDiagnostic, walletHealthNotice} = await moduleFrom('priv/static/js/node-wallet.js');
const {discoveryPath} = await moduleFrom('priv/static/js/node-wallet-channels.js');
const denied = {ok:false,kind:'rpc',error:{message:'Not permitted: method does not start with list',response:{code:1502,message:'Not permitted'}}};

test('feerates-only degradation identifies method, permission and remedy', () => {
  const summary={sources:{getinfo:{ok:true},listfunds:{ok:true},listpeerchannels:{ok:true},feerates:denied}};
  const text=walletHealthNotice(summary);
  assert.match(text,/feerates \(1502\)/);
  assert.match(text,/Balance and channel reads succeeded/);
  assert.match(text,/cln_readonly_rune/);
  assert.doesNotMatch(text,/\[object Object\]/);
});
test('source card displays nested RPC errors instead of object coercion', () => {
  const info=sourceDiagnostic('feerates',denied);
  assert.match(info.title,/Permission denied \(1502\)/);
  assert.match(info.detail,/Not permitted/);
  assert.match(info.action,/cannot broaden/);
  assert.match(info.action,/Do not substitute the spending rune/);
});
test('multiple failures do not claim successful balance reads', () => {
  const text=walletHealthNotice({sources:{listfunds:{ok:false},feerates:denied}});
  assert.match(text,/listfunds/);assert.doesNotMatch(text,/Balance and channel reads succeeded/);
});
test('transport and malformed data are not mislabeled as permission failures', () => {
  for(const source of [{ok:false,error:{message:'timeout'}},{ok:false,kind:'invalid_response'}]) {
    const d=sourceDiagnostic('listfunds',source);
    assert.doesNotMatch(d.title,/Permission denied/);
    assert.match(d.detail,/funding remains blocked/);
  }
});
test('peer discovery accepts a blank amount without choosing a funding value', () => {
  assert.equal(discoveryPath(''),'/api/node_admin/best_peers');
  assert.equal(discoveryPath(undefined),'/api/node_admin/best_peers');
  assert.equal(discoveryPath('10000'),'/api/node_admin/best_peers?amount_sats=10000');
  for(const v of [' ','1e4','10000.5','-1','0','16777216']) assert.equal(discoveryPath(v),null);
});
test('UI peer discovery uses bounded readonly path, not legacy cache', async () => {
  const cln=await read('src/cln.erl');
  const path=cln.slice(cln.indexOf('discover_wallet_peers(AmountSats) ->'),cln.indexOf('find_best_peer_to_open() ->'));
  assert.match(path,/retrieve_decrypt\(cln_readonly_rune\)/);
  assert.doesNotMatch(path,/retrieve_decrypt\(cln_rune\)/);
  assert.doesNotMatch(path,/poolboy:transaction|get_cached_channel_list|resolve_aliases/);
  assert.match(path,/max_response_bytes => 67108864/);
  assert.match(path,/retry => 0/);
  assert.match(path,/Method =:= getinfo; Method =:= listchannels; Method =:= listnodes/);
  assert.match(await read('src/damage_node_admin_http.erl'),/damage_cln:discover_wallet_peers\(AmountSats\)/);
});
test('fee warning stays degraded and does not escalate its credential', async () => {
  const http=await read('src/damage_node_wallet_http.erl');
  const cln=await read('src/cln.erl');
  assert.match(http,/health_issues => Issues/);
  assert.match(http,/andalso probe_ok\(Fees\)/);
  const feeHandler=cln.slice(cln.indexOf('    {feerates, Style},'),cln.indexOf('    {feerates, Style},')+420);
  assert.match(feeHandler,/readonly_rune = Rune/);
});

test('missing read sources do not imply successful balance reads', () => {
  const text=walletHealthNotice({sources:{feerates:denied}});
  assert.doesNotMatch(text,/Balance and channel reads succeeded/);
});
