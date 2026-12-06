# Small-funded quotes and precise preview failures

## Scope and baseline

This incremental patch is based on `damagebdd-mm-fix.zip` with
`damagebdd-mm-auth-diagnostics.patch` applied. It does not replace the original
legacy `damage_mm.erl` directly. Apply the patch from the repository root;
`git apply --check` must succeed before any source change.

No exchange transaction was executed during development. This is quote
rebalancing, not a guarantee of a fill, profitability, or a target allocation.

## What the reported error proves

`market_maker_cycle_failed` is the old generic redaction fallback. It does not
prove insufficient assets. In the earlier diagnostic, `market` failed separately
from the balance request. That market path never uses the account balance.
The actual production exception still requires the new staged output to identify.

There is nevertheless a confirmed small-wallet configuration problem: the
previous defaults held back 5 USDT and required 5 USDT notional per order. A
2.55448927-USDT available balance consequently could not fund a buy under those
defaults. This is distinct from an exception in metadata decoding.

## Changes

- New configurations no longer invent a fixed 5-USDT reserve or limit-order
  notional minimum. Both defaults are zero. Explicit persisted policy values
  remain unchanged: the micro-policy below overrides them deliberately.
- Buy quotes are clipped to the lesser of policy budget and actual available
  quote balance after reserve; fees are included in this budget. The per-order
  cap is notional, excluding fees. Frozen balances are not newly spendable.
- Sell quotes are independently clipped to available base and the base-quantity
  budget. A conservative base-denominated fee buffer is also funded. Zero USDT
  does not disable an otherwise funded SELL.
- Integer-lot binary search uses the same upward-rounded debit calculation as
  the pre-submit guard. A rounding boundary reduces size rather than silently
  dropping a fully affordable smaller order.
- Levels that cannot meet a minimum are skipped. An empty wallet gives normal
  `insufficient_funded_depth`, not an exception; automatic polling continues.
- Exchange tick/lot precision, minimum limit price and minimum limit quantity
  remain mandatory. A `minLmtVa` limit-notional field, when present, is also
  enforced. The documented `minMktVa` is for MARKET orders and is not applied
  to POST_ONLY limit quotes. An absent limit-notional field is reported as
  `limit_notional_reported => false`: it is NOT proof that the exchange has no
  other server-side restriction. Rejections still stop the cycle safely.
- Preview and cycle results include `funding` and `skipped`. Unexpected errors
  identify stage, exception kind and a module/function/arity/line location.
  No exception arguments, keys, response bodies or arbitrary metadata values
  are exposed. Metadata errors report the field, issue and value type.
- Metadata symbol matching is case-insensitive; explicitly recognised boolean
  encodings are accepted. Ambiguous, missing, malformed, floating-point money,
  and unsupported precision metadata fail closed, with a specific reason.
- The existing cycle test generator is renamed from `cycle_tests_` to
  `cycle_test_` so EUnit discovers it.

No auth, IP allowlist, proxy policy, credential selection, write-ahead journal,
UID pinning, strategy ownership, unknown-outcome reconciliation or submission
limit is removed. No existing account orders are adopted merely because they
are small. ECAI's paper engine is unchanged.

## Install and test

Pause an enabled live worker using `damage_mm:pause("DAMAGEUSDT").` before
upgrading. Pausing requests cancellation/reconciliation of this strategy's
quotes; it does not cancel unrelated orders. Resolve pending outcomes normally;
never delete the journal to clear an error.

```bash
git apply --check ~/Downloads/damagebdd-mm-small-trades.patch
git apply ~/Downloads/damagebdd-mm-small-trades.patch
rebar3 compile
rebar3 eunit --module=damage_mm_tests,damage_mm_auth_tests,damage_mm_small_tests
```

For an isolated EUnit run without starting the node, after dependencies exist:

```bash
bash scripts/test_mm_small_trades.sh "$PWD"
```

Restart the node after the successful build. Routing still uses the existing
`mm_coinstore_proxy` setting; this patch never changes it.

## Explicit small-trade policy

This is an example operational cap, not an assertion that Coinstore currently
accepts a 1-USDT order for DAMAGEUSDT. The exchange's current symbol rules are
loaded at runtime. Orders below their minimum are skipped.

```erlang
MicroPolicy = #{
    reference_price => book_mid,
    max_spread_bps => 20000,
    levels => 2,
    buy_budget_usdt => <<"2">>,
    sell_budget_base => <<"20">>,
    max_order_usdt => <<"1">>,
    min_notional_usdt => <<"0">>,
    reserve_usdt => <<"0.25">>,
    max_daily_submitted_usdt => <<"1000">>
}.

damage_mm:preview("DAMAGEUSDT", MicroPolicy).
```

This retains the operator's previously selected `book_mid` and wide-spread
allowance. The midpoint of a sparse market is not an independent valuation.
The policy limits cumulative open buy debits (including the fee buffer) to
2 USDT per generated ladder and sell principal to 20 DAMAGE, with no order
notional above 1 USDT. `levels` is a maximum, not a requirement. The existing
1,000-USDT daily submission cap is retained; it counts submitted notional, not
just completed fills.

The balances inside `funding` are authenticated available balances, not the
asset totals visible in the website's Asset panel. Review `quotes` and `skipped`.
Only after a successful, acceptable preview, opt into real trading:

```erlang
damage_mm:enable("DAMAGEUSDT", MicroPolicy).
damage_mm:status("DAMAGEUSDT").
```

Enable/pause still persist across node restarts. No new enable action occurs
when merely installing this patch or running a preview. Previously enabled
persisted configurations still resume on restart unless paused beforehand.

A remaining error such as
`{mm_stage,symbol_metadata_decode,{invalid_market_metadata,tickSz,missing,missing}}`
is a schema/metadata problem, not insufficient funding. That example illustrates
the new format; it is NOT a claimed observation from the user's exchange.

## Validation limitations

The package contains offline EUnit coverage for tiny balances, one-sided
quotes, frozen funds, minima, precision, fee rounding, staged errors/redaction,
read-only preview, and recurring-cycle idempotency. Existing auth and lifecycle
regressions are retained.

Erlang/OTP is unavailable in the build environment; compilation and EUnit were
not executed there. The independent Python integer-arithmetic checker and patch
application checks were run. They do not substitute for Erlang tests or an
integration test against the live exchange. See `VALIDATION.txt`.

## API reference

Coinstore official spot API, checked 2026-11-15:
https://coinstore-openapi.github.io/en/

The symbol metadata section distinguishes `minLmtPr`, `minLmtSz`, `tickSz`,
`lotSz` and `minMktVa`. No universal 5-USDT minimum for POST_ONLY orders is
asserted in this patch.
