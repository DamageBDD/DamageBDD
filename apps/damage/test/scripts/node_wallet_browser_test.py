#!/usr/bin/env python3
"""Headless Chromium checks for the node-admin Core Lightning wallet workflow.

All CLN endpoints are simulated in the page. No wallet, node, or network call is made.
Run from the DamageBDD app directory.
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from playwright.sync_api import sync_playwright

sys.path.insert(0, str(Path(__file__).resolve().parent))
from bdd_composer_browser_test import APP, build_preview  # noqa: E402


SUMMARY = {
    "ok": True,
    "observed_at": "2026-11-13T02:50:00Z",
    "wallet_state": "ready",
    "status_label": "Ready",
    "node": {
        "id": "02" + "ab" * 32,
        "alias": "damagebdd-node",
        "network": "bitcoin",
        "blockheight": 924321,
        "num_active_channels": 4,
    },
    "warnings": [],
    "balances": {
        "onchain": {
            "source_available": True,
            "confirmed_spendable_sats": 1862438,
            "reserved_sats": 25000,
            "unconfirmed_sats": 12000,
            "immature_sats": 0,
        },
        "lightning": {
            "source_available": True,
            "spendable_sats": 475197,
            "receivable_sats": 881003,
            "spendable_complete": True,
            "receivable_complete": True,
        },
    },
    "capabilities": {
        "receive_onchain": True,
        "receive_lightning": True,
        "send_onchain": True,
        "send_lightning": True,
        "inspect": True,
        "reason": None,
    },
    "sources": {
        "getinfo": {"name": "getinfo", "ok": True, "data": {"alias": "damagebdd-node"}},
        "listfunds": {"name": "listfunds", "ok": True, "data": {"outputs": []}},
        "listpeerchannels": {"name": "listpeerchannels", "ok": True, "data": {"channels": []}},
        "feerates": {"name": "feerates", "ok": True, "data": {"perkw": {"opening": 7500}}},
    },
}

ACTIVITY = {
    "ok": True,
    "observed_at": "2026-11-13T02:51:00Z",
    "onchain": [{"hash": "11" * 32, "blockheight": 924300, "inputs": [{}], "outputs": [{}, {}], "locktime": 0}],
    "outgoing_payments": [{
        "created_at": 1794538200,
        "status": "complete",
        "amount_msat": 21000000,
        "amount_sent_msat": 21001000,
        "destination": "03" + "cd" * 32,
        "payment_hash": "22" * 32,
    }],
    "incoming_invoices": [{
        "created_at": 1794538100,
        "status": "paid",
        "amount_msat": 42000000,
        "amount_received_msat": 42000000,
        "label": "node-wallet:fixture",
        "payment_hash": "33" * 32,
    }],
    "sources": {
        "listtransactions": {"name": "listtransactions", "ok": True, "data": {}},
        "listpays": {"name": "listpays", "ok": True, "data": {}},
        "listinvoices": {"name": "listinvoices", "ok": True, "data": {}},
    },
}

MOCK_SCRIPT = r"""
window.__walletCalls = [];
const walletRespond = (body, status = 200) => new Response(JSON.stringify(body), {
  status,
  headers: {'Content-Type': 'application/json'}
});
window.fetch = async (url, options = {}) => {
  const rawUrl = String(url);
  const path = rawUrl.startsWith('http') ? new URL(rawUrl).pathname : rawUrl.split('?', 1)[0];
  const body = options.body ? JSON.parse(options.body) : null;
  window.__walletCalls.push({path, method: options.method || 'GET', body});
  if (path.endsWith('/damage')) {
    if (window.__holdDamage) await new Promise(resolve => { window.__releaseDamage = resolve; });
    return walletRespond(window.__nodeDamage, window.__nodeDamage.ok ? 200 : 503);
  }
  if (path.endsWith('/summary')) {
    if (window.__denySummary) return walletRespond({message: "Denied"}, 403);
    if (window.__stallSummary) return new Promise((_, reject) => {
      options.signal.addEventListener('abort', () => reject(options.signal.reason), {once:true});
    });
    const snapshot = structuredClone(window.__walletSummary);
    if (window.__holdSummary) await new Promise(resolve => { window.__releaseSummary = resolve; });
    return walletRespond(snapshot);
  }
  if (path.endsWith('/activity')) return walletRespond(window.__walletActivity);
  if (path.endsWith('/invoice')) return walletRespond({
    ok: true,
    operation_id: 'invoice-fixture',
    result: {bolt11: 'lnbc210u1fixtureinvoice', payment_hash: '44'.repeat(32)},
    warnings: []
  }, 201);
  if (path.endsWith('/address')) return walletRespond({
    ok: true,
    operation_id: 'address-fixture',
    result: {bech32: 'bc1qfixtureaddress0000000000000000000000000'}
  }, 201);
  if (path.endsWith('/decode')) return walletRespond({
    ok: true,
    review: {
      type: 'bolt11 invoice',
      payable_amount_sats: 21000,
      requires_amount: false,
      destination: '03' + 'ef'.repeat(32),
      description: 'Fixture payment',
      expires_at: 1893456000,
      payment_hash: '55'.repeat(32)
    },
    decoded: {type: 'bolt11 invoice', valid: true, payment_hash: '55'.repeat(32)}
  });
  if (path.endsWith('/pay')) return walletRespond({
    ok: true,
    state: 'complete',
    message: 'The Lightning payment completed and was reconciled by payment hash.',
    operation_id: 'pay-fixture',
    payment_hash: '55'.repeat(32),
    idempotency_key: body.idempotency_key,
    reconciliation: {state: 'complete'}
  });
  if (path.endsWith('/withdraw')) return walletRespond({
    ok: true,
    state: 'complete',
    message: 'Core Lightning accepted and broadcast the withdrawal.',
    operation_id: 'withdraw-fixture',
    txid: '66'.repeat(32),
    idempotency_key: body.idempotency_key,
    verification: {ok: true, state: 'observed'}
  });
  return walletRespond({ok: false, message: `Unexpected fixture request: ${path}`}, 404);
};
"""


def run(out: Path, chromium: str) -> None:
    out.mkdir(parents=True, exist_ok=True)
    checks: list[str] = []
    errors: list[str] = []

    def passed(name: str) -> None:
        checks.append(name)
        print("PASS", name, flush=True)

    html = build_preview(node_admin=True)
    wallet_js = (APP / "priv/static/js/node-wallet.js").read_text()

    with sync_playwright() as p:
        browser = p.chromium.launch(executable_path=chromium, headless=True, args=["--no-sandbox"])
        page = browser.new_page(viewport={"width": 1440, "height": 1050}, reduced_motion="reduce")
        page.set_default_timeout(7000)
        page.on("pageerror", lambda error: errors.append(str(error)))
        page.set_content(html, wait_until="load")
        page.wait_for_function("!!window.dashboardNavigation?.activePanel")
        page.evaluate("([summary, activity]) => { window.__walletSummary = summary; window.__walletActivity = activity; }", [SUMMARY, ACTIVITY])
        node_damage = {"ok": True, "account": "ak_fixture_node", "balance_base_units": "123456789123456",
                       "decimals": 8, "observed_at": "2026-12-16T00:00:00Z"}
        page.evaluate("value => { window.__nodeDamage = value; window.__holdDamage = true; }", node_damage)
        page.add_script_tag(content=MOCK_SCRIPT)
        page.add_script_tag(type="module", content=wallet_js)

        page.locator("#dashboard-link-node-wallet").click()
        page.wait_for_function("document.getElementById('node-wallet-state-label')?.textContent === 'Ready'")
        assert page.locator("#node-wallet-admin-tab").is_visible()
        assert page.locator("#node-wallet-onchain-spendable").inner_text() != "Unknown"
        assert page.locator("#node-wallet-lightning-spendable").inner_text() != "Unknown"
        assert page.locator("#node-wallet-capability-send-lightning").inner_text() == "Available"
        passed("fresh CLN summary drives visible state, balances, and capability gates")

        balance = page.locator("#node-wallet-damage-value")
        assert balance.inner_text() == "Loading…"
        page.evaluate("window.__releaseDamage()")
        page.wait_for_function("document.querySelector('#node-wallet-damage-value').textContent === '1,234,567.89123456'")
        assert page.locator("#node-wallet-damage-address").inner_text() == node_damage["account"]
        assert page.locator("#node-wallet-damage-unit").is_visible()
        assert page.locator("#node-wallet-damage-observed").get_attribute("datetime") == node_damage["observed_at"]
        passed("the node token balance resolves independently from the CLN summary")

        page.evaluate("window.__holdDamage = false; window.__nodeDamage = {ok:false, account:'ak_fixture_node'}")
        page.locator("#node-wallet-damage-refresh").click()
        page.wait_for_function("document.querySelector('#node-wallet-damage-value').textContent === 'Unavailable'")
        assert page.locator("#node-wallet-damage-unit").is_hidden()
        assert page.locator("#node-wallet-capability-send-lightning").inner_text() == "Available"
        page.evaluate("value => { window.__nodeDamage = value; }", {**node_damage, "balance_base_units": "0"})
        page.locator("#node-wallet-damage-refresh").click()
        page.wait_for_function("document.querySelector('#node-wallet-damage-value').textContent === '0'")
        assert page.locator("#node-wallet-damage-unit").is_visible()
        passed("DAMAGE retry distinguishes a confirmed zero from an unavailable token read")

        page.evaluate("window.__holdDamage = window.__holdSummary = true; window.__releaseDamage = null")
        page.locator("#node-wallet-refresh").click()
        page.wait_for_function("!!window.__releaseDamage && !!window.__releaseSummary")
        assert balance.inner_text() == "0"
        assert page.locator("#node-wallet-damage-refresh").is_disabled()
        assert page.locator("#node-wallet-damage-observed").is_visible()
        passed("a refresh keeps the observed amount and timestamp visible while reading")
        page.evaluate("""() => {
            document.dispatchEvent(new CustomEvent('auth:changed', {detail: {authenticated: false}}));
            window.__holdDamage = window.__holdSummary = false;
            window.__releaseDamage();
            window.__releaseSummary();
        }""")
        page.wait_for_function("document.querySelector('#node-wallet-damage-value').textContent === 'Unavailable'")
        assert page.locator("#node-wallet-damage-identity").is_hidden()
        assert page.locator("#node-wallet-onchain-spendable").inner_text() == "Unknown"
        assert page.locator("#node-wallet-capability-send-lightning").inner_text() == "Unavailable"
        passed("completed reads from a previous session cannot restore either balance or capabilities")
        page.evaluate("document.dispatchEvent(new Event('auth:changed'))")
        page.wait_for_function("document.querySelector('#node-wallet-damage-value').textContent === '0'")
        assert page.locator("#node-wallet-onchain-spendable").inner_text() == "1,862,438 sats"
        passed("node unlock reloads both visible balances")

        page.evaluate("window.__holdSummary = true; window.__releaseSummary = null")
        page.locator("#node-wallet-refresh").click()
        page.wait_for_function("!!window.__releaseSummary")
        page.evaluate("""() => {
            window.__holdSummary = false;
            const {onchain, lightning} = window.__walletSummary.balances;
            onchain.reserved_sats = null;
            lightning.spendable_msat = 475197005;
            lightning.receivable_msat = "9007199254740993msat";
            document.dispatchEvent(new CustomEvent('damage:walletrefresh'));
        }""")
        page.wait_for_function("document.querySelector('#node-wallet-lightning-spendable').textContent === '475,197.005 sats'")
        page.evaluate("window.__releaseSummary()")
        assert page.locator("#node-wallet-onchain-pending").inner_text() == "Unknown"
        assert page.locator("#node-wallet-lightning-spendable").inner_text() == "475,197.005 sats"
        assert page.locator("#node-wallet-lightning-receivable").inner_text() == "9,007,199,254,740.993 sats"
        assert page.locator("#node-wallet-refresh").inner_text() == "Refresh wallet"
        passed("a newer summary wins, preserving millisats and treating missing amounts as unknown")
        page.evaluate("s => {window.__walletSummary = s; window.__denySummary = true}", SUMMARY)
        page.locator("#node-wallet-refresh").click()
        page.wait_for_function("document.querySelector('#node-wallet-notice').textContent.includes('administrator session')")
        assert balance.inner_text() == "Unavailable"
        assert page.locator("#node-wallet-lightning-spendable").inner_text() == "Unknown"
        passed("access denial clears both balance sources")

        page.clock.install()
        page.evaluate("window.__denySummary = false; window.__stallSummary = true")
        page.locator("#node-wallet-refresh").click()
        page.clock.fast_forward(21000)
        page.wait_for_function("document.querySelector('#node-wallet-notice').textContent.includes('timed out')")
        assert page.locator("#node-wallet-refresh").is_enabled()
        assert page.locator("#node-wallet-capability-send-lightning").inner_text() == "Unavailable"
        page.evaluate("window.__stallSummary = false")
        page.locator("#node-wallet-refresh").click()
        page.wait_for_function("document.querySelector('#node-wallet-state-label').textContent === 'Ready'")
        passed("a timed-out read releases the refresh button and a retry recovers")

        page.locator('[data-node-wallet-tab="receive"]').click()
        page.locator("#node-wallet-invoice-amount").fill("21000")
        page.locator("#node-wallet-create-invoice").click()
        page.locator("#node-wallet-invoice-result").wait_for(state="visible")
        assert page.locator("#node-wallet-invoice-bolt11").input_value() == "lnbc210u1fixtureinvoice"
        page.locator("#node-wallet-generate-address").click()
        page.locator("#node-wallet-address-result").wait_for(state="visible")
        assert page.locator("#node-wallet-address-value").input_value().startswith("bc1q")
        passed("receive mode creates inspectable Lightning invoices and fresh on-chain addresses")

        page.locator('[data-node-wallet-tab="receive"]').focus()
        page.keyboard.press("ArrowRight")
        assert page.locator('[data-node-wallet-tab="send"]').evaluate("e => e === document.activeElement")
        assert page.locator("#node-wallet-panel-send").is_visible()
        passed("wallet mode tabs support keyboard navigation and explicit panel state")

        page.locator("#node-wallet-send-invoice").fill("lnbc210u1fixtureinvoice")
        page.locator("#node-wallet-decode-invoice").click()
        page.locator("#node-wallet-payment-review").wait_for(state="visible")
        assert "21,000" in page.locator("#node-wallet-payment-review-list").inner_text()
        page.locator("#node-wallet-payment-confirm").check()
        assert page.locator("#node-wallet-pay").is_enabled()
        page.locator("#node-wallet-pay").click()
        page.locator("#node-wallet-payment-receipt").wait_for(state="visible")
        page.wait_for_function("document.getElementById('node-wallet-payment-receipt')?.dataset.state === 'complete'")

        # A deliberate browser retry of the same reviewed operation reuses its key.
        page.locator("#node-wallet-payment-confirm").check()
        page.locator("#node-wallet-pay").click()
        page.wait_for_function("window.__walletCalls.filter(c => c.path.endsWith('/pay')).length === 2")
        pay_keys = page.evaluate("window.__walletCalls.filter(c => c.path.endsWith('/pay')).map(c => c.body.idempotency_key)")
        assert pay_keys[0] == pay_keys[1] and len(pay_keys[0]) >= 16
        passed("Lightning payment requires decoded review and confirmation, with a stable retry key")

        page.locator("#node-wallet-withdraw-destination").fill("bc1qfixturewithdrawal000000000000000000000000")
        page.locator("#node-wallet-withdraw-amount").fill("15000")
        page.locator("#node-wallet-review-withdrawal").click()
        page.locator("#node-wallet-withdrawal-review").wait_for(state="visible")
        page.locator("#node-wallet-withdrawal-confirm").check()
        assert page.locator("#node-wallet-withdraw").is_enabled()
        page.locator("#node-wallet-withdraw").click()
        page.locator("#node-wallet-withdrawal-receipt").wait_for(state="visible")
        assert "accepted and broadcast" in page.locator("#node-wallet-withdrawal-receipt").inner_text()
        withdraw_body = page.evaluate("window.__walletCalls.find(c => c.path.endsWith('/withdraw')).body")
        assert withdraw_body["confirmed"] is True
        assert len(withdraw_body["idempotency_key"]) >= 16
        passed("on-chain withdrawal requires local review, confirmation, and idempotent broadcast")

        page.locator('[data-node-wallet-tab="activity"]').click()
        page.wait_for_function("document.querySelectorAll('#node-wallet-onchain-activity tbody tr').length === 1")
        assert page.locator("#node-wallet-payment-activity tbody tr").count() == 1
        assert page.locator("#node-wallet-invoice-activity tbody tr").count() == 1
        passed("activity keeps on-chain, outgoing, and incoming CLN records separately inspectable")

        page.locator('[data-node-wallet-tab="inspect"]').click()
        assert page.locator("#node-wallet-source-health .node-wallet-source-card").count() >= 4
        assert '"wallet_state": "ready"' in page.locator("#node-wallet-summary-json").inner_text()
        assert "withdraw-fixture" in page.locator("#node-wallet-receipt-json").inner_text()
        passed("inspect mode exposes source health, raw snapshot, activity, and operation receipt")

        page.screenshot(path=str(out / "damagebdd-node-wallet.png"), full_page=True)
        assert not errors, errors
        passed("node wallet workflow raises no browser JavaScript exceptions")
        browser.close()

    report = {"checks": checks, "count": len(checks), "errors": errors}
    (out / "node-wallet-browser-results.json").write_text(json.dumps(report, indent=2) + "\n")
    print(f"{len(checks)} node wallet browser checks passed", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", type=Path, default=Path("/tmp/damage-node-wallet-browser"))
    parser.add_argument("--chromium", default="/usr/bin/chromium")
    args = parser.parse_args()
    run(args.out, args.chromium)
