import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {parseHyg,initStellarLab} from '../priv/static/js/ecai-stellar.js';
const read=p=>readFileSync(new URL(p,import.meta.url),'utf8');
test('HYG import excludes Sun, normalizes hours, sorts, handles quoted fields and duplicate directions',()=>{
  const csv='id,hip,proper,ra,dec,mag,dist\r\n0,,Sol,0,0,-26,0\r\n1,10,"A, star",1,2,1,10\r\n2,11,B,2,-4,2,10\r\n3,12,C,3,6,3,10\r\n4,13,D,4,8,0,10\r\n5,14,duplicate,1,2,5,10\r\n6,15,missing,,0,1,10\r\n';
  const s=parseHyg(csv);assert.equal(s.length,4);assert.equal(s[0].name,'D');assert.equal(s[0].ra_deg,60);assert.equal(s[1].name,'A, star');assert.equal(s[1].ra_deg,15);assert.equal(s[2].dec_deg,-4);assert.throws(()=>parseHyg('wrong,columns\n1,2'));
});
test('dashboard mount is optional and public route wiring matches the backend',()=>{
  globalThis.document={getElementById:()=>null};assert.equal(initStellarLab(),null);delete globalThis.document;
  const tpl=read('../priv/templates/ui/dashboard/ecai_console.mustache'),consoleJs=read('../priv/static/js/ecai-console.js');
  assert.match(tpl,/data-view="stellar-navigation"/);assert.match(tpl,/data-panel="stellar-navigation" id="stellarLab"/);assert.match(tpl,/ecai-stellar\.css\?v=stellar-v1/);
  assert.match(consoleJs,/import \{initStellarLab\}/);assert.match(consoleJs,/stellarLab = initStellarLab\(\)/);assert.match(consoleJs,/state\.view === "stellar-navigation"/);
  assert.match(read('../src/ecai_app.erl'),/ecai_stellar_http,/);assert.match(read('../src/ecai_sup.erl'),/ecai_stellar_service:child_specs\(\)/);
  for(const route of ['info','run','verify'])assert.ok(read('../src/ecai_stellar_http.erl').includes('/ecai/stellar/'+route));
});
