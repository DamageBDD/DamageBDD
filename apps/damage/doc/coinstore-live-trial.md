# One live DAMAGE/USDT pair

Apply after the bootstrap patch. Compile with the recurring DAMAGE worker paused and restart the normal node using its existing state directory. Only run one node against this account and journal. Keep the other market maker disabled. Verify that the key used by Damage has spot trading permission for this pair. Successful reads alone cannot establish that permission. No withdrawal permission or additional deposit is needed for the example below.

Before starting a trial, check the [shared submission allowance and billing policy](coinstore-ecai.md). An unfilled trial consumes submission allowance. Spot billing pauses while the local maker is active.

## Review on the node

```erlang
{ok, Trial} = damage_mm:live_preview().
io:format("~p~n", [Trial]).
```

The preview only reads. Review both limit prices, both quantities and the fee allowance. A bid goes one tick above the highest external bid and an ask one tick below the lowest external ask. Neither the last trade nor a midpoint sets either price. A thin public book can be stale or manipulated. You can be filled on just one side, at a price disconnected from fair value. Only proceed if both proposed fills are acceptable.

Each order has an upper limit of 1 USDT equivalent including the modeled fee allowance. Sell principal is capped at 20 DAMAGE. Smaller saved budgets, the available balance, reserves, daily submission balance, inventory, market rules and saved spread ceiling still apply. With a 0.00428 bid, 0.046 ask, 0.00001 tick, 0.01 lot and 0.004 fee allowance, the pair is 232.17 DAMAGE at 0.00429 and 20 DAMAGE at 0.04599. The modeled buy debit is 0.9999933372 USDT and the sell allowance is 20.08 DAMAGE. These are order limits. They do not guarantee a loss limit, a fill, a target spread or depth near a fair price. An unreported exchange minimum may cause rejection.

The account must have a pinned UID, no DAMAGE/USDT orders, no frozen DAMAGE or USDT, no unresolved intents, and no active API denial. This entry point only accepts the saved paused legacy market-making profile with book_mid selected and no native or depth policy. It does not override a tighter saved spread guard, change configuration, use a treasury or start the recurring strategy. Keep any stricter saved controls in place.

## Send once

Within two minutes of the preview, substitute its full confirmation value in the following call. **This call can submit real post-only GTC orders.** It expires if the approval is late, the book edges move, the balances change or the journal or policy changes. Generate a new preview and inspect the changed values before another decision.

```erlang
damage_mm:live_confirm(Trial, {confirm_live_pair, <<"PASTE_THE_64_HEX_CHARACTERS">>}).
```

The asynchronous response `checking_live_pair` acknowledges the request. Check the outcome separately. A one-use decision is consumed before sending, even if the buy is refused. The worker sends the BUY first and checks the active set before posting the SELL. A fill, other account writer, changed book edge or ambiguous result stops new submissions. Placement is sequential and an order can fill while these checks run. There is no replenishment or automatic replay.

```erlang
damage_mm:live_status().
damage_mm:inventory(<<"DAMAGEUSDT">>).
```

Look for these fields in the status.

- `enabled => false` means the recurring strategy is paused. The separate `trial_running` flag identifies a running one-time task.
- `pair_verified_ms` records the first authenticated snapshot showing both submitted and unfilled. `public_pair_seen_ms` records the first sampled public book showing both price levels and at least the proposed size at each. Both are Unix milliseconds. An undefined timestamp means the corresponding evidence was not observed. Public quantities are aggregated and cannot establish order identity.
- `trial_orders` contains the latest local receipts, including IDs, quantity, price, status and cumulative fill. Check for fills even after a successful cleanup.
- `last_trial_result` belongs to this worker process. A restart clears it. The trial timestamps, orders and `trial_open` survive in the journal. A failed preflight may leave the previous trial's journal evidence intact. Check the start time and the current result together.

## Stop and verify

```erlang
damage_mm:live_stop().
damage_mm:live_status().
damage_mm:status(<<"DAMAGEUSDT">>).
damage_mm:inventory(<<"DAMAGEUSDT">>).
```

The worker starts a local timer before the first submission, allowing 60 seconds or the shorter saved lifetime. It requests cancellation at the end or on early stop. Network calls, a stopped node and exchange delays can extend exposure. GTC orders can stay live without the node. Keep the node running and the Coinstore open-orders screen available. An early stop returns immediately. An operator stop may finish with `reason => operator_stop` and `cleanup => confirmed`.

Verify `trial_running => false`, `trial_open => false`, confirmed cleanup and the expected balances and order count. A stopped task alone proves nothing about the orders. If cleanup is pending, check the exact order IDs on Coinstore immediately, cancel any remaining trial orders there if necessary, and keep the paused worker running to reconcile. It retries cleanup of journaled intents on restart. Never delete the journal, resubmit an uncertain order, or cancel unrelated orders. A stale pending result can persist after a later successful cleanup. Check current worker status, trial_open and inventory together.

## Offline regression tests

Run from the project root with the usual test dependencies installed.

```sh
rebar3 eunit --module=damage_mm_pair_tests,damage_mm_trial_tests,damage_mm_trial_worker_tests
```

The tests use the fake exchange, temporary state and isolated workers. Coinstore's order parameters are documented in the [official spot API](https://coinstore-openapi.github.io/en/).

## Optional longer hold after a successful trial

Apply the live-hold patch on top of the live-trial patch and restart with the maker paused and cleanup confirmed. This leaves the original 60-second preview and its confirmation unchanged. Inspect the previous pair without submitting anything.

```erlang
maps:with([trial_phase, trial_open, verified_mid_band, trial_orders],
          damage_mm:live_status()).
```

The verified band reconstructs the original two quantities at first verification. It remains historical after a fill or cancellation. For the 0.00429 bid and 0.04599 ask, the midpoint is 0.02514. The ±2% interval is 0.0246372 through 0.0256428. Neither order contributes to that interval. Leaving those quotes open longer only extends the time they are available at the displayed prices.

### Choose a duration and price limits

This optional example uses the same price boundaries as the completed one-minute trial and a 15-minute duration. An open order can be filled at any time. Consider whether you accept each side filling on its own. The spread is exceptionally wide and neither edge is evidence of fair value.

```erlang
{ok, Hold} = damage_mm:live_preview(#{
    hold_seconds => 900,
    max_buy_price => <<"0.00429">>,
    min_sell_price => <<"0.04599">>
}).
maps:with([buy, sell, maximum_turnover_usdt, planned_mid_band, hold, expires_ms], Hold).
```

Specify 61 to 3600 whole seconds, within the saved quote lifetime. Both limits must be positive decimal binaries with the buy ceiling below the sell floor. The worker recomputes prices one tick inside the current book and refuses prices beyond either boundary. Review the exact quantities even if prices improved. A lower price can buy more DAMAGE under the same 1 USDT debit cap. No order is sent during preview.

### Submit only after reviewing both orders

This separate call submits real orders. Use it only if the displayed prices, quantities and duration are acceptable. The confirmation expires two minutes after issue. Any change to the reviewed terms requires another preview. A short-trial approval cannot start a longer hold.

```erlang
damage_mm:live_confirm(Hold, {confirm_live_hold, maps:get(confirmation, Hold)}).
```

The maximum is one BUY and one SELL per confirmation. The worker never widens the saved limits or renews these orders. A detected fill, external best price change, mismatching order set, changed policy, invalid market data or a stop request triggers cleanup. A race can allow one or both orders to fill before cleanup. A restarted worker attempts cleanup only. Use the same node and journal.

```erlang
damage_mm:live_status().
damage_mm:inventory(<<"DAMAGEUSDT">>).
```

- `trial_phase` shows the current stage. During `monitoring` the worker watches the pair. The persistent strategy stays paused.
- `last_public_visible` and `last_public_sample_ms` report the most recent completed book check during the hold. They can retain historical values after cleanup. An absent public level does not prove cancellation. Check private status and inventory.
- `cancel_due_ms` is the scheduled local cancellation time in Unix milliseconds. The timer starts before the first POST. Use `damage_mm:live_stop().` to stop early. Network delays or node downtime can leave GTC orders active after the deadline. Keep Coinstore's open-orders screen available and verify terminal status for both IDs.
- `trial_phase => closed` means no trial is open. Inspect `last_trial_result`, individual order statuses and filled quantities for the outcome. If cleanup is pending, follow the recovery instructions above.

The additional offline tests run with `rebar3 eunit --module=damage_mm_hold_tests`.
