# DAMAGE/USDT native maker

This opt-in policy uses the existing Coinstore adapter, supervised worker, UID pin, order journal, recovery and pause paths. Applying the patch leaves the saved configuration intact. Keep the worker paused during review. Install all modules together and restart the release using the same persistent state directory. Never delete or recreate the journal to clear a block.

## First check

Run in the Erlang shell after compiling and loading the updated application.

```erlang
damage_mm:status(<<"DAMAGEUSDT">>).
damage_mm:native_check().
damage_mm:native_check(<<"1.95">>).
damage_mm:native_report().
```

- `native_check/0` uses 201 USDT **per side** as an illustrative capacity test. `native_check/1` changes only that threshold. Both use the saved limits and actual free balances. The public spread screen uses the tighter of 500 bps and the configured limit. They call the existing read-only account and public endpoints. They do not change worker settings.
- The capacity report gives necessary funding conditions. It deducts recorded UTC usage and applies the [cumulative submission ceiling](coinstore-ecai.md) before lot rounding, inventory adjustments and checks of sell quantity at a valid price. The minimum free USDT includes the configured reserve and buffered fee. A clear capacity screen still needs the remaining checks. A different profile can have a different reserve.
- `trade_window` analyzes up to 100 latest Coinstore prints. Only prints under 60 seconds old worth at least 1 USDT enter the statistics. It requires at least three distinct timestamps spanning one second, with limited dispersion. Stale, missing or ambiguous data can yield `insufficient` or `unavailable`. Run `damage_mm:trade_window().` to query just this public sample. This one venue cannot establish counterparty independence or supply the trading reference. The source is the [Coinstore latest trades REST API](https://coinstore-openapi.github.io/en/#latest-trades).
- `native_report/0` reads the local journal only. An empty history is normal before a native cycle. Use `takeover_status/1` for the separate external cleanup receipt. Read access and trading permission are separate. Confirm the correct UID, isolated trading writer, actual exchange permissions and pair limits independently.

For a book of 0.00428 / 0.046, the midpoint is 0.02514 and the spread rounds up to 16,596 bps. A 500 bps screen blocks this book. With 21.54102177240268 available USDT, a 0.25 reserve and 0.004 buffered fee, 201 USDT of bid principal alone requires at least 202.054 available USDT. This leaves a gap of 180.51297822759732 USDT. Two levels capped at 1 USDT and a 2 USDT debit budget impose additional limits. Neither a large DAMAGE inventory nor a larger daily submission allowance funds USDT bids.

## Independent execution data

Supply a local, operator-controlled JSON file of authenticated DAMAGE/USDT executions from at least two genuinely independent sources. A data producer and source credentials are outside this patch. The reader validates structure and consistency. It cannot authenticate a producer or establish that differently named feeds are independent. Keep the parent directory and writer trusted, restrict write access, synchronize the clock and replace the file by atomic rename on the same filesystem. Reject self-trades, replayed records and duplicated venues upstream. If reliable observations are unavailable, keep the maker paused.

The root object has exactly two fields, `symbol` with value `DAMAGEUSDT` and `observations` with an array of objects. Each row has exactly the following fields.

| Field | Required value |
| --- | --- |
| source | One configured lowercase source ID, up to 48 characters |
| ts_ms | Positive integer execution time in Unix milliseconds |
| price | Positive decimal string in USDT per DAMAGE |
| quantity | Positive decimal string in DAMAGE |

The file must be regular, at most 256 KiB with up to 512 rows. Use 2–8 unique configured IDs. Each must have at least three distinct timestamps spanning at least 1000 ms. Every row must qualify. The defaults require at least 1 USDT per row and all records younger than 60 seconds. The oldest row controls expiry. Maintain more than one refresh interval of validity. Per-source dispersion and cross-source divergence default to 200 bps. A source contributes one median to the final median regardless of trade count. Per-source VWAP and TWAP are diagnostics. TWAP holds each price until the next timestamp, through the last observation.

Use the following read-only function after binding the real absolute path, source IDs and independently reviewed lower and upper prices. Pass price bounds as decimal binaries. The ceiling must be above the floor and at most 1.25 times the floor.

```erlang
PreviewNative = fun(Path, Sources, Floor, Ceiling) ->
    case damage_mm:native_profile(Path, Sources, Floor, Ceiling) of
        {ok, Policy} ->
            #{feed => damage_mm:reference_status(Policy),
              depth => damage_mm:depth(Policy)};
        Error -> Error
    end
end.
```

`reference_status/1` checks the file by itself. `depth/1` additionally checks the book, balances, rules, exposure and proposed ladder. Review `blocked`, `depth_check`, `native_limits`, `inventory_sizing`, `reference_data`, `funding` and `skipped`. A successful preview has no trading authority. A stale or divergent feed, one-sided book or excessive spread stops the native policy. Never substitute the screenshot price, a wide midpoint or a duplicate feed.

## Starter limits and operating behavior

The supplied profile is a **small test profile**. Its 1.95 USDT per side target is far below 201 USDT. It sets two levels per side, 1 USDT per order, 2 USDT bid debit, 2 USDT sell principal, 500 DAMAGE sell principal limit and a 19.5 USDT reserve. A 50% target by base value and up to 100 bps of size reduction trim the overweight side only. It uses fixed-point sizing with available funds, frozen exposure, inventory headroom, exchange precision, maker fee and a 20 bps fee buffer. Existing base reserve, maximum inventory and policy minimum notional still apply.

The UTC limits are 4 USDT combined submitted principal, 2 USDT fee-inclusive buy debit and 500 DAMAGE fee-inclusive sell debit. **These allow at most one complete target ladder per UTC day.** The 60 second lifetime is checked during polling, with a normal 10 second refresh. Replacement can exhaust the allowance even without any fills. A worker left enabled can resume after the UTC rollover or when a block clears. Review limits separately before considering sustained quoting. The starter settings neither guarantee continuous liquidity nor meet a 201 USDT target.

The normal `damage_mm:enable/2` entry point persists authorization for real orders. A paused native activation first checks for a clear takeover, verified UID, empty journal and account order sets, current market, reference, depth and funding. The worker rechecks inputs during each batch. Native mode rejects other account orders for this pair, including unfamiliar IDs that mimic its own prefix. It subtracts owned volume when checking the external book. Every price must be inside the approved absolute limits and within ±2% of the independent price on the correct side. Total quoted spread must stay strictly below 150 bps. The starter blocks a reference jump above 200 bps relative to the last accepted ladder under the same policy, and movement above 15 bps during placement.

The worker posts sequentially, alternating sides. Each intent and debit is persisted before the request. A local veto before the adapter call can undo that intent. Rejected and uncertain submissions remain charged. An interrupted write or unconfirmed venue result can require manual review. A changed rule set, competing order or fill during placement stops the batch. The worker attempts cleanup of its own journaled orders after verified-account failures. Outages, timeouts or a stopped node can leave orders resting. Polling provides no exchange-side expiry or atomic two-sided placement. Use `damage_mm:pause(<<"DAMAGEUSDT">>).` and verify both the journal and actual open orders before changing modes.

## Monitoring and accounting

`native_report/0` shows up to 96 events newest first. Observations reflect reconciled quantities and visible public depth in the same ±2% reference band. Public values may include owned orders. Do not add the two. A replacement can produce both pre- and post-placement observations. Pass ratios cover valid samples only. Inspect timestamps, age, latest failures and stale events separately. The worker records observations during enabled cycles. A paused or stopped node offers no continuous monitoring.

Order accounting uses cumulative fills with per-order watermarks, including terminal fills. Missing cumulative quote amounts leave incomplete turnover marked unavailable. Balance changes include transfers and unrelated operations. The journal alone cannot establish fees or realized P&L.

For a separate calculation, call `damage_mm_performance:settled(Opening, Rows)` with a verified opening position and complete chronological execution statement. Opening needs `uid` as a binary, `quantity` and `cost_usdt`. Each row needs the same `uid`, `symbol` as `<<"DAMAGEUSDT">>`, unique binary `trade_id`, integer `ts_ms`, binary `side` (`BUY` or `SELL`), `quantity`, `notional_usdt`, binary `fee_currency` (`DAMAGE` or `USDT`) and `fee`. Supply exact decimal binaries for monetary values. The calculator uses moving-average cost and returns realized USDT P&L, closing basis and fees. It does not verify statement provenance or account for missing transfers.

Keep a backup of the state directory. Before rolling back, pause and confirm cleanup, then restore the reviewed previous policy using the new code. Older builds may reject the new saved keys and journal atoms. Preserve all counters, receipts and holds.
