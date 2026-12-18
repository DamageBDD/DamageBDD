# Inspect a thin DAMAGE/USDT book

Install this patch after the native maker patch. Compile the release and load the new modules with the maker paused. The commands below read the existing Coinstore account and public market. They do not change settings, write the order journal, move funds or contact the order submission or cancellation endpoints.

## Check both budgets with no assumed price

```erlang
{ok, Study} = damage_mm:bootstrap().
maps:with([screen_blockers, saved_limits, starter_limits], Study).
maps:get(history, Study).
```

The default target is 1.95 USDT of principal per side. The saved configuration is compared to the sizing limits of the native starter profile. Both use the account's available balances. To test another amount, use `damage_mm:bootstrap(#{target_usdt => 201}).` This input only changes a diagnostic threshold.

`necessary_condition_failures` includes the existing quote-currency capacity checks and a sell-budget test. Assume a reference between the best bid and best ask. No ask above 1.02 times the best public ask can count in a ±2% band around that reference. Round this upper limit down to the tick, then round the minimum required base quantity up to the lot. This is an optimistic bound. The actual reference, buffered fee, available base, order caps and spread can require more or make the ladder infeasible.

At an ask of 0.046, the highest in-band price is at most 0.04692. The saved 20 DAMAGE sell budget could contribute at most 0.9384 USDT. The theoretical lower bound for 1.95 USDT at that extreme is 41.57 DAMAGE. This is neither a price recommendation nor a sufficient budget. A 19.5 USDT starter reserve with a 0.004 buffered fee requires at least 21.4578 USDT available on the bid side. Check each profile's reserve separately.

## Read the historical sample

The operator can change `min_trade_usdt` (default 1) and `history_days` (default 30, range 1–90). Only the latest 100 public trades returned by Coinstore are considered. Coverage may be much shorter than the requested interval. The newest raw print stays visible even when excluded. Stale prints are removed before applying the value filter. Median and volume-weighted average use every qualifying trade. For the time-weighted average, simultaneous trades are grouped at their volume-weighted price and carried to the next timestamp. Long inactive gaps can dominate that statistic. With fewer than three qualifying trades or fewer than two distinct times, any partial statistics are flagged insufficient. Historical statistics never choose a reference or satisfy the live feed policy.

## Compare hypothetical ladders

A reference must be supplied explicitly. Use an independently justified decimal binary, a short non-sensitive source label and the real observation and expiry times in Unix milliseconds. Maximum validity is one hour from observation. Keep the original timestamps on repeated checks. The program cannot authenticate a label. If there is no trustworthy price, stay with the checks above.

```erlang
Compare = fun(Price, Source, ObservedMs, ExpiresMs) ->
    damage_mm:bootstrap(#{reference => #{
        price => Price, source => Source,
        observed_ms => ObservedMs, expires_at_ms => ExpiresMs
    }, shock_bps => 2000})
end.
```

The label accepts letters, digits, dots, hyphens and underscores, starting with a letter or digit. The price must lie inside the observed book. An expired or future reference, a running maker, pending cleanup, journaled or active orders, or a recorded trading denial blocks the simulation. The public spread can remain wide during this hypothetical analysis. The existing live spread and independent-source checks are unchanged.

Review `simulation.saved` and `simulation.starter`. Only sizing and depth are modeled under the declared price, including inventory adjustments where applicable, tick and lot rounding, daily balances and fees. Neither the saved reference policy nor its price corridor is used to authorize a trade. Empty `model_blockers` describes the scenario only. `screen_blockers` remains separate and `live_eligibility` is always `not_evaluated`.

`stress` compares each side separately with keeping the original balances. One scenario fills the entire bid ladder then reduces the marked price by 20%. The other fills the asks then raises the mark by 20%. Change `shock_bps` from 1 through 10000. Negative `vs_hold_usdt` indicates underperformance relative to holding. The buy scenario also marks acquired inventory to zero. The two results are alternatives. Neither measures portfolio-wide risk, partial executions, future replenishment, actual execution fees or guaranteed maximum loss.

## Watch from the Erlang shell

```erlang
{ok, Watcher} = damage_mm:bootstrap_watch(#{}, 6).
```

This prints a compact read-only report immediately and then 10 seconds after each completed sample. The second argument is the number of samples, from 1 to 360. Stop early with `Watcher ! stop.` The watcher stops after the current read on caller exit or a stop message, and on a failed account or market read. Public history errors are reported separately. It does not renew the reference, run after restart or persist observations. No external inference service is used.
