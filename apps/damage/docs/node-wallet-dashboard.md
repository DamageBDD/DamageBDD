# Node wallet dashboard

## Purpose

The **Node wallet** page shows the DAMAGE held by the node’s æternity account
alongside the operator controls for its Core Lightning wallet. The DAMAGE card
identifies the node by its public address and has its own balance read and
observation time. The dashboard header shows the signed-in account’s assets.

The page provides four modes:

- **Receive** — create a fixed-amount BOLT11 invoice or a fresh on-chain address.
- **Send** — decode and review a Lightning invoice before paying, or review an
  on-chain withdrawal before broadcasting.
- **Activity** — inspect CLN on-chain transactions, outgoing payments and incoming
  invoices as separate ledgers.
- **Inspect** — view source health, the raw observed snapshot and the most recent
  operation receipt.

The page is server-rendered only for `node_admin` users, and every API route repeats
the node-admin authorization check. Hiding a navigation item is not treated as an
authorization boundary.

## Dashboard integration

The dashboard route is `/#node-wallet-admin-tab`. The distinct ID avoids colliding
with the existing account wallet modal, which already owns `node-wallet-tab`.

Relevant files:

- `priv/templates/ui/dashboard/node_wallet_tab.mustache`
- `priv/static/css/node-wallet.css`
- `priv/static/js/node-wallet.js`
- `src/damage_node_wallet_http.erl`
- `src/cln.erl`
- `src/damage_cln.erl`

## Node-admin API

| Method | Route | Purpose |
|---|---|---|
| `GET` | `/api/node_admin/wallet/damage` | Node address and exact token balance. `balance_base_units` is a decimal string on success. An unavailable read returns HTTP 503 and a null balance. |
| `GET` | `/api/node_admin/wallet/summary` | Fresh node state, balances, capabilities, fee estimates and raw source observations |
| `GET` | `/api/node_admin/wallet/activity` | `listtransactions`, `listpays` and invoice activity |
| `POST` | `/api/node_admin/wallet/address` | Generate `bech32`, `p2tr` or both address forms with `newaddr` |
| `POST` | `/api/node_admin/wallet/invoice` | Create a fixed-amount BOLT11 invoice with a unique operator label |
| `POST` | `/api/node_admin/wallet/decode` | Decode and validate a BOLT11 invoice for review |
| `POST` | `/api/node_admin/wallet/pay` | Reconcile by payment hash and send with `xpay` |
| `POST` | `/api/node_admin/wallet/withdraw` | Broadcast from the CLN internal on-chain wallet with `withdraw` |

GET and POST responses are marked `no-store` so an operator does not accidentally
read a browser/proxy-cached wallet state.

## Truthful status model

Every summary records `observed_at` and independently probes:

- the `damage_cln` manager,
- `getinfo`,
- `listfunds`,
- `listpeerchannels`, and
- `feerates`.

The visible state is one of:

- `ready` — manager, node and all wallet read sources responded without sync warnings;
- `degraded` — the node responded but one or more nonessential read sources failed;
- `syncing` — CLN reports chain or Lightning sync warnings;
- `unavailable` — the configured CLN backend or `getinfo` is unavailable;
- `unconfigured` — required CLN connection configuration is incomplete;
- `disabled` — CLN is disabled for this DamageBDD node.

Unknown data is represented as `null`/“Unknown”, never silently converted to zero.
The UI displays the same snapshot used for balance derivation, capability gates and
raw inspection.

### Balance semantics

- **On-chain spendable** includes only confirmed, unreserved outputs from
  `listfunds`.
- Reserved, unconfirmed and immature outputs remain separate and are never added
  to spendable funds.
- **Lightning sendable** is the sum of reported `spendable_msat` values from
  `listpeerchannels`.
- **Lightning receivable** is the sum of reported `receivable_msat` values.
- A channel sum is labelled partial unless every reported channel supplied the
  relevant amount.

A send capability is disabled when its required source is unavailable, when the
node reports a sync warning, or when no spendable balance is reported.

## Send safety

### Lightning

1. The browser calls `decode` and displays the payment hash, destination, amount,
   description and expiry.
2. Amountless invoices require an explicit amount.
3. Any change to the invoice, amount or limits invalidates the review.
4. The operator must tick an explicit confirmation.
5. The server checks `listpays(payment_hash)` before sending. A complete or pending
   payment is not sent again.
6. A freshly observed server-side wallet snapshot must still allow Lightning sends.
7. The payment is submitted with `xpay`; the deprecated `pay` RPC is not used as a
   fallback.
8. The result is reconciled again through `listpays`. A preimage or a complete
   payment record is required before the receipt is called complete.
9. Interrupted or contradictory outcomes are returned as `unknown` with an explicit
   instruction not to retry until the payment hash is inspected.

### On-chain

1. The browser builds a local review showing the full destination, amount, fee
   policy, minimum confirmations and source wallet.
2. Any field change invalidates the review.
3. The operator must tick an explicit confirmation.
4. A fresh server-side snapshot must still allow on-chain sends.
5. CLN performs validation, signing and broadcast through `withdraw`.
6. The returned transaction ID is looked up in `listtransactions` and included in
   an inspectable receipt.
7. If transport fails after submission, the outcome is `unknown`; the operator is
   told not to submit again until `listtransactions` has been inspected.

## Idempotency and retries

Each reviewed spend receives a browser-generated operation key. The server binds
that key to a SHA-256 fingerprint of the reviewed inputs. Reusing the key with
changed inputs returns `idempotency_key_conflict`.

Receipts are retained in an ETS table for 24 hours. The table is transferred to
the DamageBDD supervisor when the request process exits, so normal request
completion does not discard it. Replays return the original receipt and preserve
its HTTP outcome class (`complete`, `pending`, `failed`, or `unknown`).

This store is **application-lifetime idempotency**, not durable restart recovery.
A full node/application restart clears the ETS table. The payment-hash preflight
and CLN activity reconciliation provide an additional Lightning duplicate barrier,
but operators must still inspect uncertain outcomes after a restart. A future
production hardening step is to persist operation fingerprints and receipts in a
node-local durable store.

## CLN compatibility

The implementation uses narrow CLN RPC wrappers only:

- `newaddr`, `invoice`, `decode`, `xpay`, `withdraw`,
- `listfunds`, `listpeerchannels`, `listpays`, `listtransactions`, and `feerates`.

`xpay` is available in current Core Lightning releases and replaced the older
operator flow based on `pay`. The configured node must expose the CLN REST methods
and run a release that supports the submitted `xpay` controls. In particular,
`maxdelay` requires a CLN release that supports that option; upgrade an older node
rather than falling back automatically to a different payment RPC.

## Verification

Run from the Damage application directory:

```sh
node --check priv/static/js/node-wallet.js
node --test test/scripts/node_wallet_dashboard.test.mjs \
  test/scripts/dashboard_navigation.test.mjs
python test/scripts/test_node_admin_navigation.py
python test/scripts/test_tax_dashboard_navigation.py
python test/scripts/dashboard_navigation_browser_test.py \
  --out /tmp/damage-dashboard-browser --chromium /usr/bin/chromium
python test/scripts/node_wallet_browser_test.py \
  --out /tmp/damage-node-wallet-browser --chromium /usr/bin/chromium
rebar3 compile
```

The browser wallet test stubs CLN responses and verifies status rendering, receive
operations, review/confirmation gates, stable retry keys, activity separation and
raw inspection. It does not move real funds. Before production use, compile the
full OTP application and perform small-value staging tests against the exact CLN
version and REST/rune configuration used by the node.
