# DAMAGE/USDT depth checks

The existing Coinstore adapter, account identity checks, state directory, journal and worker remain in use. No change to saved budgets or trading authorization is required to run diagnostics. Deploy all changed modules together through the normal release process. Test on your release OTP version before deployment. Keep the journal intact.

## Read-only checks in the Erlang shell

```erlang
damage_mm:status(<<"DAMAGEUSDT">>).
damage_mm:depth(#{}).
```

The second call reads the configured Coinstore account and the public book. Keep balances private. A disabled worker can still be diagnosed. If authentication fails, run damage_mm_coinstore:diagnose(). Review trading_denied, worker errors, pending orders and cleanup before changing policy. Never clear the journal to bypass an uncertain submission.

- public_mid_band and owned_mid_band use ±2% around the displayed book midpoint. Public levels include your orders. Do not add these totals together.
- owned and planned use ±2% around the strategy reference. The preview estimates release of frozen balances for recognized orders. Live replacement rechecks actual available balances after confirmed cancellation.
- spread_bps_ceiling rounds up for display. The policy compares the exact spread against 150 basis points. A missing side gives undefined spread.
- blocked reports a reference or planning failure. spread_requires_explicit_reference means external quotes are too far apart. A missing external side can also stop midpoint pricing. Do not widen the guard to accept a distorted midpoint.
- depth_check evaluates a new ladder. off means no depth policy. ok is independent of account restrictions, worker authorization and future fills.

## Simulate a policy without persisting it

```erlang
damage_mm:depth(#{reference_price=>book_mid,depth_policy=>#{target_usdt=>201}}).
```

201 USDT per side is an illustrative threshold above 200. No budget is raised automatically. To model a wide book, bind an independently verified positive decimal price as a binary to VerifiedPrice in the shell first. The following function only previews.

```erlang
Simulate = fun(Price) ->
    damage_mm:depth(#{reference_price=>Price,
        depth_policy=>#{target_usdt=>201,expires_at_s=>erlang:system_time(second)+600},
        levels=>3,half_spread_bps=>50,level_step_bps=>25,
        buy_budget_usdt=>210,sell_budget_base=>50000,max_order_usdt=>70})
end.
```

Call Simulate(VerifiedPrice) only with an independent price. These are synthetic test sizes. The screenshot last trade, midpoint and first ask establish no fair price. Review tick rounding, fee buffer, free inventory, reserves, skipped levels and daily_remaining_usdt. At about 420 USDT per full replacement, the [200 USDT cumulative guard](coinstore-ecai.md) blocks even the first ladder. Check `blocked` alongside `depth_check`.

## Operational limits

The existing damage_mm:enable/2 persists the supplied policy and authorizes real orders. Review the complete merged configuration first. Keep the policy off until the account, price source, daily allowance and inventory are reconciled. A policy map requires target_usdt and, for a fixed reference, an expires_at_s Unix timestamp within one hour. Renew only after independent verification. Expiry triggers cleanup on the next successful worker check. Exchange outages, backoff or a stopped worker can leave orders resting. This is not exchange-side expiry.

The worker alternates sides, checks the full replacement allowance before the first placement, and checks each submission again. Orders are sequential. A fill, failed request or later risk check can leave temporary one-sided exposure. The worker attempts cleanup on errors. owned_depth reflects last observed order quantities, not guaranteed public liquidity. A shortfall can cause full cancellation and replacement. If replacement fails its checks the worker can remain unquoted. Monitor daily consumption and cleanup.

To stop, use damage_mm:pause(<<"DAMAGEUSDT">>) and verify cleanup and active orders on Coinstore. To revert the optional policy while paused, configure depth_policy => off and reference_price => book_mid together and restore previously reviewed limits. Do not leave a fixed reference behind without its expiry guard. Restore the earlier config before rolling back code because older releases reject the new key.
