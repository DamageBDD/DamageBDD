# Legacy BTC submission: explicit operator quarantine

## This is a risk decision, not proof of cancellation

The legacy intent `dmm2-19aa16-e2ec980774f34a2e9941` has no recorded
placement acknowledgement or rejection. Not-found lookup and empty execution
history do not establish a terminal result. The preferred path remains positive
exchange evidence and ordinary reconciliation.

This optional shell-only recovery permits an administrator to ACCEPT the risk
that a legacy BTC sell may already have filled or could still execute. It archives
that one unknown intent, retains its spending charges, and deducts a separately
reviewed BTC hold from future replenishment sizing. It does not assert rejection,
cancellation, non-submission or zero fills. An amber dashboard warning remains.

Recovery does not send or cancel exchange orders and does not call a wallet. It
never enables either strategy. The separate explicit `enable` command authorizes
future trading under the saved policy.

## Eligibility

Only a paused BTCUSDT replenisher with exactly one legacy pending intent qualifies.
The intent must be a strategy-owned SELL, at least one hour old, `cancel_pending`,
`unknown`, `not_found`, without a saved venue order ID, submission receipt, or
recorded fill. Configuration, journal and a fresh authenticated exchange snapshot
must agree on the account UID. An active row with the same client ID OR the same
symbol, side, price and original quantity blocks recovery. An economic match is
only a reason to STOP, not permission to adopt or cancel another order.

Any newly identifiable order must use normal evidence-based reconciliation. This
is not a general-purpose mechanism to ignore timeouts or rejection receipts.

## Install

Base: treasury and funding-enable patches plus submission-receipts/test fix.
The optional dashboard warning hunk expects the account-connections version of
`treasury-allocation/app.js`; it also uses a section shared by the prior visual UI.
Do not force rejected hunks or replace an entire unrelated file.

```sh
PATCH="$HOME/Downloads/damagebdd-mm-operator-recovery.patch"
git apply --check "$PATCH" && git apply "$PATCH"
bash scripts/test_mm_recovery.sh
```

Restart the node with the successful build, preserving journals, credentials,
routing, and BTC's persistent pause. The DAMAGE strategy is not reconfigured.
After recovery a journal is version 2: older MM builds reject that version instead
of silently ignoring the hold. Do not roll back just the recovery-aware code.

## Review (no mutation)

```erlang
{ok, BTCRecoveryReview} = damage_mm_recovery:review(
    "BTCUSDT",
    <<"dmm2-19aa16-e2ec980774f34a2e9941">>,
    #{hold_btc => <<"0.00002">>}
).
```

The 0.00002 BTC example is a 2,000-sat local allowance for the old 1,500-sat sell,
including a cushion. It is NOT a claim about actual fees, exchange-side
cancellation, or a guaranteed monetary loss ceiling. Review the returned UID,
price, quantity, hold and warning. Current fee metadata sets a minimum acceptable
hold, not a proof of historical execution cost. A hold cannot be spent as part of
this recovery.

`recovery_busy_retry` means a cleanup read is already in progress; wait for
`damage_mm_funding:status()` to report `busy => false`, then retry the review.
No need to cancel that task or terminate the worker.

## Accept unknown outcome (local journal mutation only)

This is optional. Do not run it unless you deliberately accept the unresolved
order risk rather than wait for exchange confirmation.

```erlang
damage_mm_recovery:quarantine(BTCRecoveryReview, #{
    accept_unknown_outcome => true,
    note => <<"Operator accepts the unresolved legacy BTC sell risk; retain 2000 sat hold.">>
}).
damage_mm_funding:status().
```

The reviewed decision expires after ten minutes and is rechecked against fresh
exchange data and unchanged policy/intent/counters. The network task is read-only;
the owning worker performs the local commit in its mailbox, with no concurrent
cycle. The full pre-decision journal is backed up in the same state directory,
then the new checksummed journal is atomically replaced using existing disk code.
The original intent remains under `operator_quarantines`; no historical counter
is refunded. A lost reply can be retried with the SAME review: the decision is
idempotent and cannot add the hold twice.

Expected status after commit: paused, disabled, zero active strategy reservations,
plus `warning => operator_accepted_unknown_order_risk`, the quarantine details and
`quarantined_btc_hold => <<"0.00002">>`. "Paused" no longer means the old order
was exchange-confirmed canceled; the new risk fields must be retained in monitoring.

## Resume separately (REAL future trading authority)

```erlang
damage_mm_funding:enable(#{}).
damage_mm_funding:status().
```

This reuses saved limits. It does not resubmit the old client ID. With the reported
9.7596 USDT balance and a saved target of 5 USDT, a successful cycle should report
`treasury_ready` with no new replenishment sell, assuming balances/policy have not
changed. Later sells remain limited by the BTC hold, reserve, cooldown and existing
spending limits. Daily rollover remains normal; recovery does not reset counters.

Active-list and direct-lookup evidence is checked again before new orders. A
reappearing selector or economic candidate blocks with `recovery_order_reappeared`.
The hold is NOT automatically released, even if there are no lookup results. No
bulk reset, force cancellation, or hold-release API is included.

## Independent node-wallet capacity

The user's observed 104,850 sats are one confirmed output. The existing 100,000-sat
untouched-output reserve protects that whole output, yielding zero selectable
capacity. This recovery neither reduces that reserve nor top-ups Coinstore.
Even a reserve-from-change design would leave only 3,850 sats for a transfer at the
1,000-sat fee allowance; it would not support the earlier 250,000-sat request.
The 25,086 Lightning-local sats are not included in on-chain allocation capacity.

## Tests and limitations

`test_mm_recovery.sh` runs the new offline EUnit cases and existing MM/funding
regressions, plus Node tests evaluating the actual dashboard status renderer.
The authoring environment had Node but no Erlang runtime; Erlang/EUnit execution
must be performed in the repository before deployment. No real network request
or financial action is part of those fixtures.

This is single-node recovery on the existing local durable store, not distributed
consensus. Operate one writer for the exchange account/symbol. Backups and audit
entries contain private order metadata: protect them like the existing journal.
