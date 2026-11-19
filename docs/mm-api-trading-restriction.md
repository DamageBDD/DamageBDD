# Coinstore 3130: recorded refusal, not an unknown order

## Evidence and scope

The operator's saved receipt for BTCUSDT intent
`dmm2-19aa16-b6417116c4894c17db9d` records:

- POST `/api/trade/order/place`, HTTP 200;
- application code `3130`;
- message `This currency pair does not support API Key trading.`

This is direct evidence of a refused placement, unlike the older unrecorded
intent `dmm2-19aa16-e2ec980774f34a2e9941`. It does not prove that every
Coinstore account is barred from BTCUSDT, or establish why this account/pair
is restricted. Coinstore must clarify the permission/symbol policy.

The public API reference documents nonzero application codes as failures,
but its inspected error table did not enumerate 3130. This patch therefore
requires the exact observed code, message, method, endpoint and HTTP status.
A bare `3130`, a different message, HTTP failure, timeout, duplicate code,
missing lookup or empty history is NOT reclassified by this new rule.

Reference checked: https://coinstore-openapi.github.io/en/
No authenticated exchange or wallet request was made during development.

## Behaviour

1. The adapter returns `rejected` for the full matching placement refusal.
2. The receipt, full original intent and original outcome are durably retained
   in `submission_rejections`. Submission/daily/lifetime counters are not refunded.
3. After verifying account identity and reading active orders, the serialized
   cycle repairs an existing matching receipt previously classified `unknown`.
   Known exchange IDs, recorded fills, accepted states, mismatched receipt IDs
   or conflicting active evidence prevent this automatic repair.
4. Only that rejected intent leaves the pending set. The older operator
   quarantine and its 0.00002 BTC hold remain unchanged.
5. A durable `api_trading_block` prevents subsequent placement attempts,
   including after restart or an accidental `enable` call.
6. The dashboard shows **API trading unavailable** and preserves the separate
   legacy unknown-outcome warning. No automatic market-order, key, account,
   proxy, symbol or browser-trading fallback is added.

Balances and symbol metadata are not evidence that API placement is permitted.
A successful preview remains only a funding/pricing preview.

## Installation

Apply after operator recovery and submission receipts. The source patch is
also checked against the state before the optional funding-revalidation change.
Retain the corrected submission test from the earlier test-only patch.

The BTC replenisher is already paused in the supplied log. Keep it paused:

```erlang
damage_mm_funding:status().
```

From the repository root:

```bash
PATCH="$HOME/Downloads/damagebdd-mm-api-restriction.patch"
git apply --check "$PATCH" &&
git apply "$PATCH" &&
bash scripts/test_mm_api_restriction.sh
```

After compilation and EUnit pass, restart with the updated build. Keep the
saved pause, credentials, journals, quarantine backup and proxy configuration.
Do not hot-load only part of this patch into a running cycle.

The paused worker performs account-verified cleanup automatically. Then:

```erlang
damage_mm_funding:status().
```

Expected once a cleanup cycle completes for this receipt:

```erlang
#{enabled => false, state => paused, cleanup => confirmed, active_orders => 0,
  api_trading => #{state => denied, code => <<"3130">>,
                   reason => exchange_api_trading_disabled},
  rejected_submission_count => 1,
  quarantined_order_count => 1, quarantined_btc_hold => <<"0.00002">>}
```

These are partial fields, not an exact full-map assertion. A conflicting
exchange observation or identity failure remains blocked for investigation.
Do not quarantine the newer refused submission or delete any journal.

## Exchange permission remains a separate requirement

Contact Coinstore with the account UID, BTCUSDT symbol, endpoint, error code,
message and timestamp. Ask whether BTCUSDT spot placement is allowed for that
account/API key and what approved configuration is required. Do not send the
secret key. Read-only API success does not override the placement refusal.

Do not use node-wallet deposits, larger orders, new client IDs or order-type
changes to test a workaround. This patch cannot enable access at Coinstore.

## Explicit re-arm only AFTER Coinstore resolves permission

There is no automatic expiry of the persistent block and no browser control
that bypasses it. Once the operator has obtained exchange confirmation,
while the strategy is paused, not busy and has no pending orders:

```erlang
%% Records operator acknowledgement only. Does not enable or submit anything.
damage_mm_restriction:acknowledge_exchange_resolution("BTCUSDT", #{
    allow_new_attempt => true,
    exchange_reference => <<"COPY_ACTUAL_COINSTORE_SUPPORT_REFERENCE">>
}).
```

This stores `state => operator_acknowledged` on the permission record, keeps
the rejected intent archive/counters and all quarantine holds, and leaves the
strategy disabled. It is the operator's statement, NOT a cryptographic proof
of exchange authorization. Never put keys or secrets in the reference field.

Only after reviewing the current balances and policy does this separate call
authorize real BTC selling:

```erlang
damage_mm_funding:enable(#{}).
```

A new matching refusal immediately reinstates the block. A timeout still
retains an unresolved intent. No blind POST retry is added.

## State compatibility

The first archived 3130 refusal upgrades that symbol's journal to version 3.
Older maker code rejects version 3 rather than silently ignoring the block.
Do not roll back to an old binary or delete/restore a stale journal to bypass
this check. Normal schema-1/2 journals remain readable and are not upgraded
unless a matching refusal is resolved.

## Validation boundary

Node rendering tests exercise the real `drawStatus` function with fixtures.
EUnit covers exact refusal classification, conservative nonmatches, persistent
receipt migration, conflicting evidence, account pin checks, retained caps and
quarantine, no resubmission after restart, and separate explicit re-arm.

The development environment has Node but no Erlang/rebar3, so compilation,
EUnit and live integration were not executed here. The test script deliberately
fails when rebar3 is unavailable; passing JavaScript checks alone is not a
successful installation test. Run the full script in the repository before
deployment. No funds were moved and no exchange actions were executed.
