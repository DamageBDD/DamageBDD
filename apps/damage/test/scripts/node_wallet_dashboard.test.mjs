import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

const root = new URL('../../', import.meta.url);
const read = (path) => readFile(new URL(path, root), 'utf8');

const jsSource = await read('priv/static/js/node-wallet.js');
const moduleUrl = `data:text/javascript;base64,${Buffer.from(jsSource).toString('base64')}`;
const wallet = await import(moduleUrl);

const [template, shell, sidebar, http, cln, facade, app, webdriver] = await Promise.all([
  read('priv/templates/ui/dashboard/node_wallet_tab.mustache'),
  read('priv/templates/ui/dashboard/page_shell.mustache'),
  read('priv/templates/ui/dashboard/sidebar.mustache'),
  read('src/damage_node_wallet_http.erl'),
  read('src/cln.erl'),
  read('src/damage_cln.erl'),
  read('src/damage_app.erl'),
  read('src/damage_webdriver.erl')
]);

test('formatters preserve unknown values instead of presenting them as zero', () => {
  assert.equal(wallet.formatSats(null), 'Unknown');
  assert.equal(wallet.formatSats(undefined), 'Unknown');
  assert.equal(wallet.formatMsatAsSats(undefined), 'Unknown');
  assert.match(wallet.formatMsatAsSats(1500), /1\.5 sats/);
});

test('node DAMAGE preserves atomic precision and distinguishes unavailable from zero', () => {
  assert.equal(wallet.formatDamage('0', 8), '0');
  assert.equal(wallet.formatDamage('1', 8), '0.00000001');
  assert.equal(wallet.formatDamage('643300001864', 8), '6,433.00001864');
  assert.equal(wallet.formatDamage('4200000000000000', 8), '42,000,000');
  assert.equal(wallet.formatDamage('900719925474099312345678', 8), '9,007,199,254,740,993.12345678');
  for (const value of [undefined, null, 0, '', '-1', '1e8', '0.00']) {
    assert.equal(wallet.formatDamage(value, 8), null);
  }
  assert.equal(wallet.formatDamage('1', 18), null);
});

test('node wallet page is node-admin-only and fully wired into dashboard navigation', () => {
  assert.match(sidebar, /id="dashboard-link-node-wallet"/);
  assert.match(sidebar, /data-dashboard-panel="node-wallet-admin-tab"/);
  assert.match(shell, /id="node-wallet-admin-tab"/);
  assert.match(shell, /\{\{\{node_wallet_tab\}\}\}/);
  assert.match(shell, /\/static\/js\/node-wallet\.js/);
  assert.match(shell, /\/static\/css\/node-wallet\.css/);
  assert.match(app, /damage_node_wallet_http/);
  assert.match(webdriver, /<<"node-wallet-admin-tab">>/);
});

test('operator workflow exposes receive, send, activity and inspect modes with explicit confirmations', () => {
  for (const mode of ['receive', 'send', 'activity', 'inspect']) {
    assert.match(template, new RegExp(`data-node-wallet-tab="${mode}"`));
    assert.match(template, new RegExp(`data-node-wallet-panel="${mode}"`));
  }
  assert.match(template, /id="node-wallet-payment-confirm"/);
  assert.match(template, /id="node-wallet-withdrawal-confirm"/);
  assert.match(template, /Decode and review/);
  assert.match(template, /Review withdrawal/);
  assert.match(template, /Unknown values remain unknown/);
});

test('node-admin wallet API covers status, receive, review, send and inspection routes', () => {
  for (const route of ['summary', 'activity', 'address', 'invoice', 'decode', 'pay', 'withdraw']) {
    assert.match(http, new RegExp(`/api/node_admin/wallet/${route}`));
  }
  assert.match(http, /maps:get\(node_admin, AuthState, false\)/);
  assert.match(http, /damage_cln:status\(\)/);
  assert.match(http, /damage_cln:list_transactions\(\)/);
  assert.match(http, /fun damage_cln:feerates\/0/);
});

test('Lightning sends use xpay with decode, payment-hash reconciliation and no deprecated pay fallback', () => {
  assert.match(http, /damage_cln:decode_invoice\(Invoice\)/);
  assert.match(http, /damage_cln:list_pays\(#\{payment_hash => PaymentHash\}\)/);
  assert.match(http, /damage_cln:xpay_invoice\(Invoice, Opts\)/);
  assert.doesNotMatch(http, /damage_cln:pay_invoice\(/);
  assert.match(http, /already complete; no second payment was sent/);
  assert.match(cln, /\/v1\/xpay/);
  assert.match(cln, /amount_msat, maxfee, retry_for, maxdelay/);
});

test('on-chain withdrawals require confirmation and idempotency and return inspectable transaction evidence', () => {
  assert.match(http, /confirmation_required/);
  assert.match(http, /idempotency_key/);
  assert.match(http, /damage_cln:withdraw\(Destination, Amount/);
  assert.match(http, /verify_withdrawal\(Txid\)/);
  assert.match(http, /Do not submit again until listtransactions is inspected/);
  assert.match(cln, /\/v1\/withdraw/);
  assert.match(cln, /\/v1\/listtransactions/);
  assert.match(facade, /withdraw\(A, B, C\) -> call\(withdraw/);
});


test('retry safety retains operation keys and gates new spends on a fresh CLN snapshot', () => {
  assert.match(jsSource, /idempotency_key: operationKey\("node-wallet-pay"\)/);
  assert.match(jsSource, /idempotency_key: state\.paymentReview\.idempotency_key/);
  assert.match(jsSource, /idempotency_key: operationKey\("node-wallet-withdraw"\)/);
  assert.match(jsSource, /idempotency_key: state\.withdrawalReview\.idempotency_key/);
  assert.match(http, /ensure_wallet_capability\(send_lightning\)/);
  assert.match(http, /ensure_wallet_capability\(send_onchain\)/);
  assert.match(http, /cancel_operation\(IdempotencyKey\)/);
  assert.match(http, /operations_heir\(\)/);
  assert.match(http, /\{heir, Pid, node_wallet_operations\}/);
  assert.match(http, /claim_operation\(IdempotencyKey, lightning_payment, Fingerprint\)/);
  assert.match(http, /claim_operation\(IdempotencyKey, onchain_withdrawal, Fingerprint\)/);
  assert.match(http, /idempotency_key_conflict/);
  assert.match(http, /replay_receipt\(Receipt, Req, State\)/);
  assert.match(http, /unknown -> 502/);
  assert.match(http, /operation_fingerprint\(Term\)/);
  assert.match(http, /private, no-store/);
});
