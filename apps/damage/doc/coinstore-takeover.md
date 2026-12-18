# Coinstore DAMAGE/USDT handover

Apply after the depth and 1101 recovery patches. Build and deploy the changed modules together. Keep a single writer and the existing persistent state directory. The takeover code does not enable trading, change limits or submit new orders. Confirm the prior operator has stopped and identify their order IDs independently. A client ID suffix is a grouping heuristic only.

## Inspect without trading

Use the configured node with the expected Coinstore UID already pinned. For cleanup, the native worker must be running, paused and idle with an empty native journal.

```erlang
damage_mm:status(<<"DAMAGEUSDT">>).
damage_mm:takeover_status(<<"DAMAGEUSDT">>).
damage_mm:inventory(<<"DAMAGEUSDT">>).
{ok,External} = damage_mm:external_orders(<<"DAMAGEUSDT">>).
io:format("~p~n",[External]).
```

The inventory compares principal with frozen funds. Fees, other markets, fills and non-atomic snapshots may explain mismatches. Status lists account and policy issues. Even an empty list does not verify trading permissions, other API clients, price safety or funding sufficiency. Check damage_mm:depth(#{}) separately. Native active_orders is not an account count.

## Preview only

```erlang
{ok,Preview} = damage_mm:cleanup_preview(<<"DAMAGEUSDT">>).
io:format("~p~n",[Preview]).
```

The default selects only client IDs ending in major. For specific venue order IDs use cleanup_preview(Symbol,{ids,[Id1,Id2]}), with binary IDs from the current account. The all_external selector includes every non-native order, including manual bids. Review the complete list. Never assume that a previous snapshot still matches. The hash binds the selection, account state, configuration and issue time. It is a consistency check, not authorization. Previews expire after five minutes. Select small batches on slow connections.

## Live cancellation only after explicit review

The following call sends real cancellation requests. Use only after verifying every selected row belongs to an order you intend to cancel. Enter the displayed confirmation hash as a binary in place of the placeholder. Do not run unattended.

```erlang
damage_mm:cleanup_confirm(Preview,{confirm_cancel,<<"REPLACE_WITH_REVIEWED_HASH">>}).
```

This runs sequentially, with a durable pending file before each request. It can stop after partial completion. Each cancellation uses a single venue order ID. The worker checks the terminal result, active list and both account balances before continuing. Fills or unexpected releases halt the batch. Check the stopped order as well as the confirmed list. A rejection, timeout or crash may leave a pending record. Do not retry blindly.

## Reconcile without another cancellation

```erlang
damage_mm:cleanup_reconcile(<<"DAMAGEUSDT">>).
damage_mm:takeover_status(<<"DAMAGEUSDT">>).
```

Reconciliation can write a local receipt but sends no cancellation. If terminal status is unavailable, the pending file blocks new cleanup and native quoting. Verify the exact venue order through Coinstore, resolve any still-open order with the venue, then reconcile again. Never delete pending state to bypass verification. Receipts are saved beside the worker journal as DAMAGEUSDT.takeover_pending.<digest>.receipt and include private balances. If an order was filled or balances differ, inspect the receipt and take a fresh snapshot before proceeding. Do not roll back to older code while a cleanup is unresolved.

## Conflicting client ID after cancellation

Keep the worker paused. The normal strict lookup still rejects a conflicting client ID. Missing or nonterminal results receive three additional GET attempts with short delays. No cancellation is resent.

```erlang
{ok,Review} = damage_mm:cleanup_review(<<"DAMAGEUSDT">>).
io:format("~p~n",[Review]).
```

Compare original and venue with the exchange order history. Verify the exact venue order ID, status CANCELED, zero fills, original quantity, pair, side, price and the reported client ID. Check with Coinstore if identity is uncertain. A missing client lookup alone proves nothing. Any blockers prevent correction. For operator review, eligibility is limited to an unfilled major sell or a matching numeric echo of an unfilled compact UUIDv4 order. Both require unchanged other orders and exact balance release.

Only after independent confirmation, substitute the exact reviewed binary ID and confirmation hash below. The five-minute review is checked again against fresh data. This writes a local receipt with both IDs and clears only that pending entry. It sends no cancellation and starts no trading.

```erlang
damage_mm:cleanup_resolve(Review,
    {confirmed_canceled,<<"REVIEWED_ORDER_ID">>,<<"REVIEWED_HASH">>}).
```

Recheck takeover_status and make a fresh preview. A repeated ID conflict still stops the batch. Do not delete the pending file or use an old confirmation.

## Numeric client ID on canceled major sells

For a persisted cleanup intent, cleanup_reconcile/1 also checks the observed numeric echo of an exactly 20-digit client ID followed by major. Only the decimal value of that prefix qualifies. A canceled, entirely unfilled sell may report either zero or the full original quantity as leavesQty. The venue ID, symbol, price, side, size, account, exact balance release and other active orders must still agree. Any conflicting client lookup blocks the automatic match. Both IDs are retained in the receipt. The ordinary trading adapter and all pre-cancel checks remain strict.

After deployment run damage_mm:cleanup_reconcile(<<"DAMAGEUSDT">>). This only reads the exchange and updates local evidence. Check takeover_status and generate a new preview before authorizing further cancellations. The previous approval is never resumed. Within a newly confirmed batch, each matching terminal result allows the next approved order to proceed.
## Numeric client ID after cancellation of an external UUID order

Some terminal responses for external orders report only the initial decimal digits of the client ID. This is an observed behavior, not a documented guarantee. The takeover worker recognizes a positive decimal echo for a 32-character lowercase compact UUIDv4 BUY or SELL only when reconciling an existing cancellation. An ID that starts with a letter has no decimal prefix. The adapter's separate zero-placeholder checks are unchanged.

The exchange order ID identifies the order. Even two UUIDs starting with the same digit must reconcile independently. The worker checks the account, original client lookup, side, symbol, price, quantity, absence from the active book, unchanged other orders, and exact changes to available and frozen balances. It requires CANCELED with no fill, allowing zero or the full original quantity as remaining. A missing client lookup alone cannot release the pending record. A numeric ID in the active book that equals the echo blocks reconciliation.

Keep the worker paused. Run these calls one at a time after deploying the module.

```erlang
damage_mm:cleanup_review(<<"DAMAGEUSDT">>).
damage_mm:cleanup_reconcile(<<"DAMAGEUSDT">>).
damage_mm:takeover_status(<<"DAMAGEUSDT">>).
```

Review reads the current evidence. If it reports blockers, investigate before proceeding. Reconciliation performs exchange reads and records local evidence without sending another cancellation. Check for pending_id => none. Do not replay the interrupted batch. Generate a fresh preview and review every selected order before approving further cancellations.

### Exponent-like client IDs

One canceled UUID order starting with `9e5e16` returned `900000`. For a leading decimal coefficient followed immediately by `e` and digits, the reconciliation check consumes the entire first exponent. It checks the exact integer result using a maximum of 15 output digits. This is a local safety limit. A longer result blocks this match without falling back to the coefficient. The worker never uses this value to select an order. All other cancellation checks still apply.

For an interrupted batch, keep the worker paused and use the review and reconciliation calls above. Confirm the pending ID has cleared before generating a fresh preview. Reconciliation does not resume cancellations.
