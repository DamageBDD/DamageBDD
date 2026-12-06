# BTC replenisher: final-snapshot revalidation

## What this repairs

Applies after `damagebdd-mm-operator-recovery.patch` and the submission-receipts
patch. It changes only `damage_mm_funding.erl` and `damage_mm_cycle.erl` in
production; tests/scripts and this note are new.

`treasury_plan_changed` is a **local pre-submission check**, not a Coinstore
rejection. The old `before_submit/5` rebuilds the treasury plan from the last
book/balance read but requires the earlier quote's price to equal the rebuilt
quote's price exactly. A one-tick ask change can fail this check even when
reference movement, funding and all other policy checks pass. The check also
fails if the newly fundable quantity shrinks. The status alone does not tell us
which of those comparisons failed in a particular live cycle.

For example, at a synthetic 100,000.00 USDT/BTC ask, a one-USDT chunk can request
0.000010 BTC. At a final ask of 100,000.01, a 0.000001 BTC lot size requires
rounding that chunk down to 0.000009 BTC. Passing the earlier price and quantity
to the new guard is wrong. Removing the guard is also wrong.

## Change

The cycle now builds the final BTC sell from the **same final snapshot** used
by the funding guard, before a new client ID, journal intent or submission
charge is created. BTC quantity can only stay the same or shrink relative to
the first plan; it is rounded down to the current lot. The selected quote is
then checked by both the existing affordability guard and the existing strict
treasury guard. Pause/config authorization is checked again after the reads.

The configured external-reference movement limit remains enforced, and a
proposed-to-final sell-price movement must fit the existing `reprice_bps`.
No spread, drift, fee, daily, lifetime or wallet limits are raised.

A final snapshot that needs no sale returns `treasury_ready` or `refill_waiting`
with the actual funding reason and no POST, new intent, or submission charge.
The final plan/reference, rather than the stale first plan, supplies status and
journal reference fields. `funding.pre_submit_revalidated => true` appears
when a final quote is selected (including a selection skipped on minimum size).

Post-only construction, verified UID, opposite-side account-order checks,
minimum sizes, fee buffers, durable-before-POST sequencing, and unknown-result
handling remain. No retry or reinterpretation of an already submitted intent
is introduced. There is no market-order fallback.

## Quarantine and state

The quarantine record, local 0.00002 BTC hold, and previously charged spending
counters remain. There is no journal migration/reset, new operator approval,
release of the hold, node-wallet transfer, credential change, or automatic
increase of budgets. The existing single writer continues to own the cycle.
Other account writers still need operational coordination; these reads do not
make a cross-service exchange snapshot atomic.

`cleanup => confirmed` and `pending_orders => []` in the reported failure mean
there are no unresolved orders in the *active strategy journal*. They do not
prove the quarantined legacy request was canceled at the venue.

## Install

In the running Erlang shell, pause only the replenisher:

```erlang
damage_mm_funding:pause().
damage_mm_funding:status().
```

Before deployment, check it is disabled and has finished active cleanup
(`busy => false`, `active_orders => 0`, or an empty `pending_orders`). Keep its
journal and quarantine backup. Do not repeat quarantine.

From the repository root:

```bash
PATCH="$HOME/Downloads/damagebdd-mm-funding-revalidation.patch"
git apply --check "$PATCH" &&
git apply "$PATCH" &&
bash scripts/test_mm_funding_revalidation.sh
```

The script runs the independent integer check, `rebar3 compile`, and the new
EUnit suite plus the existing funding, recovery, submission, lookup, client-ID,
maker, authentication and small-trade suites. Deploy/restart using the
successfully tested build, retaining the saved pause, routing settings and
journals. Do not hot-load only one of the two changed modules while a cycle is
active. No schema or supervisor change is required.

Read-only preview with saved policy:

```erlang
damage_mm_funding:preview(#{}).
```

A preview has no authority to place orders and does not prove live execution.
After reviewing it, resume the existing authorized funding policy:

```erlang
%% REAL automatic BTC sales can resume under the saved policy.
damage_mm_funding:enable(#{}).
damage_mm_funding:status().
```

An immediate status can still show the last paused result. Inspect a completed
cycle: `treasury_ready` (no refill needed), `refilling` (orders outstanding), or
`refill_waiting` (look at `funding.reason` / `skipped`), with `failures => 0`
and an updated `last_success_ms`. The operator-accepted-risk warning and
0.00002 BTC hold should remain. `treasury_price_drift_limit`, stale feeds,
identity changes and uncertain exchange outcomes still block rather than
relax a safety limit.

Repeated `rebalance/1` calls do not bypass worker backoff. No reset or new
quarantine is needed for this local planning race.

## Tests and limitations

Thirty new EUnit cases include the original exact-price failure, one-tick
repricing, lot-boundary resizing, price decreases, reserves/fees/quarantine,
minimum sizes, daily/lifetime/cooldown limits, stale data, identity changes,
manual opposite orders, pause during the final reads, unknown submissions,
exact durable intent-before-POST, and retention of quarantine/counters.
The adapter uses only the existing offline fake; no live credentials or
wallets are used by these tests.

The independent Python check exercises the one-tick arithmetic regression and
5,000 deterministic integer cases. It is **not** execution of the Erlang code.
Forward/reverse patch, exact-source, shell syntax and whitespace checks are
recorded in `VALIDATION.json`. Erlang/OTP and rebar3 were not available in the
authoring environment, so **compilation and EUnit have not run here**. Run the
included test script in the repository before deployment. No live order,
cancellation, wallet or quarantine action was performed while building this
patch.
