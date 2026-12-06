# Supervised DAMAGE/USDT rebalancing

This package replaces the legacy live `damage_mm` loop. The `ecai_mm` observer,
its paper ledger, dashboard and settings are unchanged. Installation does not
place orders. A saved, explicit enable operation is required once per market.

## Install

From the unpacked bundle, with the node source checkout available:

```sh
python3 scripts/install_mm_fix.py /path/to/DamageBDD --check
python3 scripts/install_mm_fix.py /path/to/DamageBDD
bash scripts/test_mm_fix.sh
cd /path/to/DamageBDD
rebar3 compile
rebar3 eunit --module=damage_mm_tests
```

The installer verifies the two supplied original source files before replacement,
backs up every existing changed file, and adds an idempotent wrapper around the
actual local `damage_sup:init/1`. It preserves the other child specifications,
replaces the obsolete singleton `damage_mm` child with `damage_mm_sup`, and does
not guess the rest of your root supervisor. Unexpected source drift aborts before
any changes. The included unified patch is available for a reviewed merge when
your checkout has additional changes.

Restart the node once using its normal launcher/service. Do not hot-load the new
callback module into a worker holding the legacy record state. Subsequent worker
failures and node restarts do not require repeated shell startup commands.

## Preview, enable once, then leave the node running

The existing `coinstore_api_key` and `coinstore_api_secret` secrets are used.
Use a dedicated spot-trading account/key with no withdrawal permission and only
one trading node/strategy managing this account and symbol.

The following are **example exposure limits**, not a valuation recommendation.
This example explicitly chooses the external order-book midpoint and allows the
extremely wide spread in the supplied book. Initially that midpoint was 0.032695,
not the 0.064 last trade. With the default spread guard, such a book is blocked.

```erlang
MMPolicy = #{
    reference_price => book_mid,
    max_spread_bps => 20000,
    buy_budget_usdt => <<"25">>,
    sell_budget_base => <<"400">>,
    max_order_usdt => <<"10">>,
    max_daily_submitted_usdt => <<"1000">>
}.

damage_mm:preview("DAMAGEUSDT", MMPolicy).

%% LIVE: saves the policy and starts automatic post-only quoting.
damage_mm:enable("DAMAGEUSDT", MMPolicy).

damage_mm:status("DAMAGEUSDT").
```

Select your actual budgets before enabling. For an operator-selected fixed
reference, replace `book_mid` with its decimal binary, e.g. the `reference_price`
value you have independently approved; do not automatically treat last trade as
fair value. A fixed reference removes the midpoint spread gate but retains
funding, post-only, price-movement and inventory controls. It remains fixed until
you change it; it is not an external live valuation feed.

`enable/2` authenticates a balance read and pins that account's UID. It refuses to
silently repin an already configured market to a different account. Decimal
amounts are strings/binaries or whole integers, not floats.

Configuration is stored under `damage_config:state_dir()/live-mm`, or the explicit
`{damage, [{mm_state_dir, "/persistent/path/live-mm"}]}` application setting.
The standalone fallback is the OS user-state directory for `damagebdd`.
The directory must be writable and survive deployments/restarts. Protect it and
include it in operational backups. The installer never edits it.

## Pause and status

```erlang
damage_mm:pause("DAMAGEUSDT").
damage_mm:status("DAMAGEUSDT").
damage_mm_control:status().
```

Pause is saved before the live worker is interrupted. An in-flight POST may already
have reached the exchange. The worker reconciles it and cancels its own orders;
wait for `state => paused, active_orders => 0` before considering cleanup complete.
A network outage can prevent cancellation; `cleanup => pending` is not success.
A deliberate `enable/2` resumes from the saved journal. A pause survives restart.
For planned maintenance, pause and verify cleanup before shutting down the node.
A crash/shutdown itself cannot guarantee that resting exchange orders are cancelled.

Statuses include `quoting`, `paused`, `insufficient_funded_depth`, `blocked`, and
`not_running`; `busy`, `failures`, `last_success_ms`, and the block reason aid
operations. A healthy empty wallet does not manufacture funded liquidity.

## Execution guarantees and limits

* One supervised worker per symbol, one linked/monitored reconciliation task,
  one timer, and bounded exponential backoff. Credentials/feed unavailability do
  not block node bootstrap or cause an unbounded supervisor restart storm.
* Public depth is separate from private active orders. Reference calculations
  subtract account orders from displayed depth so the bot does not steer its
  reference with its own quotes. Failure to establish an external two-sided
  reference blocks midpoint quoting rather than fabricating prices.
* Live prices and quantities use 18-decimal fixed-point arithmetic. Coinstore
  `tickSz` and `lotSz` are precision counts (10^-n), not minimum price or quantity.
  The authenticated symbol metadata supplies current precision, minima and fees.
* Buys are priced below the chosen reference and sells above it, with opposite
  public/account-order checks. All placements use `POST_ONLY`; no market orders,
  artificial fills, wash trades, or last-price targeting are implemented.
* A checksummed journal is synced and atomically renamed before each submission.
  API acknowledgements are not counted as confirmed quotes. Unknown submissions
  are looked up by the same client ID; they are never blindly sent again.
* Only this implementation's reserved per-symbol `dmm2-...` client IDs are adopted
  and cancelled. Untagged legacy orders and manual/other-strategy orders are left
  alone. Cancel selected legacy orders separately when they lock funds you intend
  to use. Do not assign this reserved namespace to other orders.
* Every tracked cancellation must reach a terminal order state before replacement.
  Partial fills are reflected by re-reading actual free balances. Frozen funds
  are released only hypothetically for a preview, never to finance a POST.
* Actual free funds, fee reserves, per-order and side budgets, a base-inventory
  ceiling, and a durable daily submission cap bound placement. Balances, account
  orders, metadata and the public book are refreshed before each POST.
* No independent policy bypass is provided through the old `place_order/4`
  helper; it now returns an error. This is a node-operator execution path with
  its own limits, not a replacement for user-scoped `damage_inventory_policy`.

This is a **single-node, single-account writer**, not distributed exchange fencing.
Do not run duplicate nodes or another writer on the same account/symbol. Exchange
post-only semantics are relied upon for races after the final local book check.
There is no guarantee of fills, profit, or future portfolio value.

A crash after journaling but before a POST and a timeout after acceptance can be
indistinguishable. If lookup remains absent/NOT_FOUND, the engine deliberately
stays blocked rather than assume the order never existed. It retries read/cancel
reconciliation; an unresolved exchange outcome can require operator/exchange
investigation. Do not delete the journal to force a resume. The implementation
does not claim exactly-once execution under storage loss, rollback, concurrent
writers, or power loss beyond the local filesystem's durability guarantees.

`max_daily_submitted_usdt` counts gross attempted order notional, including
cancel/replace turnover and rejected attempts; it is not a daily loss limit. It
resets on a forward UTC day transition, not a worker restart. Tune it consciously;
reaching it intentionally blocks new quotes. Long-lived unchanged quotes are
kept until their configured lifetime or a repricing/funding change.

The default policy uses three levels, a 15-second check interval, a one-hour
maximum lifetime for unchanged quotes, a 5-USDT reserve and a 1,000,000-base-unit inventory ceiling.
These are implementation defaults, not financial recommendations. `enable/2`
accepts a partial policy update, but does not accept keys, an execution adapter,
or unrecognized settings.

## Compatibility

`setup_ladders/1`, `rebalance/1`, legacy `rebalance` messages and `run_strategy`
messages only request the same serialized worker cycle. They cannot create a
second loop or bypass a pause. `stop/1` saves a pause and requests cleanup.
`damage_mm_sup:reconcile_from_env/0` now reconciles durable live settings.
Legacy `market_rules`, `mm_params`, LTR bias and the ECAI paper enable flag do not
authorize trading or override this saved live policy.

The legacy unaudited write helper, websocket debug loop, all-ticker convenience
call and incorrect conversion/rate calls return explicit errors. The book and
midpoint helpers remain read-only; their float output is display-only. The live
engine does not use those float helpers.

## Validation

The bundle includes offline EUnit coverage for decimal precision, spread guards,
funding, ownership, stale feeds, cancellation acknowledgements, ambiguous writes,
restart reconciliation, daily-cap persistence, account changes, corrupted state,
responsive status, timer coalescing, durable pause and root-supervisor integration.
The fake exchange never retrieves secrets or sends HTTP requests.

The build environment did not have an Erlang runtime/compiler, so compilation and
EUnit execution were **not performed here**. Installer preflight/application,
idempotence, source-drift refusal, backup creation and structural checks were run.
Run the included tests and the repository build before enabling live execution.
No authenticated Coinstore request or real exchange order was made during this work.

## API references checked

Original adapter/signing contracts were supplied in `Pasted text.txt`; the inventory
adapter itself is left unchanged. Current public protocol references:

- https://coinstore-openapi.github.io/en/ (signing, post-only placement, order lookup/cancellation)
- https://coinstore-openapi.github.io/cn/ (tickSz/lotSz precision terminology)
