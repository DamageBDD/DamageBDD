import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
const read = p => readFile(new URL('../' + p, import.meta.url), 'utf8');
const ui = 'apps/damage/priv/ui/';
test('uses the existing default logo, not a replacement mark', async () => {
  for (const path of ['treasury-allocation/index.html', 'account-exchange/index.html', 'account-exchange/node-access.html']) {
    const s = await read(ui + path);
    assert(s.includes('/static/img/logo.png')); assert(!s.includes('>D/</span>'));
  }
});
test('new account UI never calls node APIs or stores credentials in browser storage', async () => {
  const s = await read(ui + 'account-exchange/app.js');
  assert(!s.includes('/api/admin/')); assert(!s.includes('/api/inventory/execute'));
  assert(!/localStorage|sessionStorage|innerHTML|console\.log/.test(s));
  assert(s.includes('clearSecrets()')); assert(s.includes('credentials: \'same-origin\''));
  assert(s.includes('X-Damage-Account-Owner')); assert(s.includes('X-Damage-Settings-Action'));
});
test('account handler retains auth, origin checks and response allowlist', async () => {
  const s = await read('apps/damage/src/damage_account_exchange_http.erl');
  assert(s.includes('damage_auth:authenticate')); assert(s.includes('damage_settings_http:csrf_check'));
  assert(s.includes('process_flag(sensitive, true)')); assert(s.includes('public_result(Result)'));
  assert(!s.includes('secrets:')); assert(!s.includes('damage_mm:enable')); assert(!s.includes('damage_mm_topup:'));
});
test('node authorization remains enforced and forbidden page links to account workspace', async () => {
  const s = await read('apps/damage/src/damage_mm_allocation_http.erl');
  assert(s.includes('case damage_settings_http:node_admin(Req) of'));
  assert(s.includes('cowboy_req:reply(403,headers')); assert(s.includes('damage_account_exchange_http:trails()'));
  const html = await read(ui + 'account-exchange/node-access.html');
  assert(html.includes('/dashboard/account/exchanges')); assert(html.includes('does not grant node-admin'));
});
