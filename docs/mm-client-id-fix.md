# Coinstore zero client-ID echo: reconciliation hotfix

## Confirmed input

The supplied read-only probe for `1881928021051210` reported the same verified
exchange UID, symbol `DAMAGEUSDT`, side `SELL`, price `0.03088`, original quantity
`20`, cumulative fills `0`, and status `CANCELED`. The sole identity difference
was Coinstore's `clOrdId: "0"` instead of the journaled `dmm2-...` ID.
`leavesQty: "20"` was also returned; this is not treated as a synthetic fill or
as proof that the canceled order remains open. Only the verified terminal status
allows the journaled reservation to be removed.

The old guard wrongly required both IDs to echo exactly. The probe establishes
this response, not why Coinstore returned zero, and does not establish the
outcomes of the other pending orders.

## Scope

Apply **after** `damagebdd-mm-order-reconciliation.patch` and its auth/small-trade
prerequisites. Changes are limited to the live Coinstore adapter, its reconciliation
cycle, regression tests, these notes and a test command wrapper. No changes to
credentials, routing, budgets, enable state, journal version, dashboard or ECAI.

- Recognize only the observed `"0"` client-ID placeholder (including numeric JSON
  `0` normalized to the same representation). Missing, empty or arbitrary
  conflicting client IDs do not become wildcards.
- Require a positive, previously journaled exchange order ID, an exact returned
  exchange-ID match, and matching symbol, side, price and original quantity.
  The cycle's pinned UID and cumulative-fill non-regression checks remain in force.
- Retain the internal client ID as the journal key. Store the reported echo as
  `exchange_client_id` and the matching basis as `identity_match`.
- Associate active rows with an existing journal entry by that saved exchange ID,
  subject to the same checks. Do not adopt unowned zero-echo orders or infer
  ownership from price/quantity. Avoid counting one order twice in funding and
  external-depth calculations.
- Cancel an acknowledged order by its saved exchange ID using a one-element
  `orderIds` array. Only unacknowledged intents fall back to the original client
  ID. A fresh identity-check failure prevents that cancellation attempt.
- A cancellation ACK and an absent/unknown lookup still cannot release funds.
  Each order must independently obtain a verified terminal orderInfo result.

The relevant official API contracts are:
- Lookup: `GET /api/v2/trade/order/orderInfo`, selecting `ordId` or `clOrdId`.
- Cancellation: `POST /api/trade/order/cancelBatch`, body containing `symbol`
  and the numeric `orderIds` array.
- Documentation: https://coinstore-openapi.github.io/en/

The zero-echo exception is based on the supplied probe, not on a documented
promise that Coinstore always uses zero for a missing client ID.

## Install

Keep this maker paused. In the running node:

```erlang
#{enabled := false} = damage_mm:status("DAMAGEUSDT").
```

From the repository root:

```bash
PATCH="$HOME/Downloads/damagebdd-mm-client-id-fix.patch"
git apply --check "$PATCH" &&
git apply "$PATCH" &&
rebar3 compile &&
rebar3 eunit --module=damage_mm_client_id_tests,damage_mm_order_lookup_tests,damage_mm_tests,damage_mm_auth_tests,damage_mm_small_tests
```

Stop at any failed build or test. Restart the node using the compiled build, while
retaining the saved pause, existing state directory and previously working
Coinstore routing configuration. Do not delete or manually re-key the journal.
Restarting avoids an in-flight task mixing old and new helper code.

The supervised paused worker automatically reconciles outstanding orders. An
explicit retry, still subject to its backoff, is:

```erlang
damage_mm:rebalance("DAMAGEUSDT").
damage_mm:status("DAMAGEUSDT").
```

The retry is asynchronous. Read status again after the cycle completes; its
initial `ok` is not cancellation confirmation. `state => paused` and
`active_orders => 0` describe this strategy's orders, not unrelated/manual orders.
The other two reservations are checked independently; they are not assumed to
be canceled because the first order was.

After verified cleanup, this guarded command resumes **real quoting** with the
previously saved policy, without increasing budgets:

```erlang
case damage_mm:status("DAMAGEUSDT") of
    #{enabled := false, state := paused, active_orders := 0, busy := false} ->
        damage_mm:enable("DAMAGEUSDT", #{});
    Status ->
        {not_ready, Status}
end.
```

Do not enable while `cleanup => pending` or `state => blocked` remains.

## Tests and limits

`damage_mm_client_id_tests` uses the observed reply as a fixture, plus synthetic
cases for conflicting IDs/economics, missing ACKs, partial fills and regressions,
account changes, duplicate active rows, cancellation selection, repeated cycles,
and preservation of unrelated orders. It uses the existing in-memory exchange
fixture and temporary journals. It never retrieves credentials or sends HTTP.

This delivery's environment has no Erlang runtime/compiler. EUnit and compilation
were **not run here**. Patch application/round-trip and lexical checks are recorded
in the bundle's `VALIDATION.json`; those are not substitutes for the commands above.
No authenticated exchange calls, cancellations, or live trades were performed.

A timed-out submission that never yielded a saved ordId AND has no exact returned
client-ID match remains ambiguous and blocked. This fix intentionally does not
resolve such an intent by guessing from amount or price, resetting state, or
sending a new order.

## Commit

```bash
git add -- apps/damage/src/damage_mm_coinstore.erl \
  apps/damage/src/damage_mm_cycle.erl \
  apps/damage/test/damage_mm_client_id_tests.erl \
  docs/mm-client-id-fix.md scripts/test_mm_client_id_fix.sh
git diff --cached --check
git commit -m "fix(mm): reconcile Coinstore zero client-id echoes by saved order id" \
  -m "Preserve local intent keys; validate venue ID, order terms and fill progression. Cancel acknowledged orders by venue ID and retain unresolved reservations."
```
