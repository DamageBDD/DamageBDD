# Coinstore funding activation, direct routing and larger BTC deposits

Applies after `damagebdd-mm-treasury.patch`. This is a narrow fix, not a new
funding engine or a permission to send funds. It changes no saved policy,
credential, journal, order identifier, turnover counter or prepared transaction.

## Confirmed first-activation defect

In the treasury bundle, `damage_mm_funding:policy/1` returns the entire normalized
BTC configuration, including `expected_uid => undefined` for a new worker.
`enable/1` passes that map to `damage_mm:enable/2`. The latter correctly rejects
an explicitly supplied UID different from the authenticated UID: `undefined`
is not the real UID. Preview does not go through that enable guard.

The fix binds the candidate configuration to the UID just obtained from the
authenticated balance read. It independently rejects conflicting saved BTC and
DAMAGE pins; the existing durable enable gate and controller recheck the stored
BTC pin. It does not repin existing accounts or reset journals.

A genuine pin mismatch still produces `exchange_account_identity_changed`.
Inspect only the pins, without exposing secrets:

```erlang
[{S, maps:get(expected_uid, damage_mm_config:load(S))}
 || S <- [<<"DAMAGEUSDT">>, <<"BTCUSDT">>]].
```

Do not clear a real conflicting pin to enable trading against another account.

## Install and activate

From the repository root:

```sh
git apply --check "$HOME/Downloads/damagebdd-mm-funding-enable-fix.patch" &&
git apply "$HOME/Downloads/damagebdd-mm-funding-enable-fix.patch" &&
rebar3 compile &&
rebar3 eunit --module=damage_mm_funding_enable_tests,damage_mm_funding_tests
```

This patch changes only the funding wrapper, with no worker record/state change.
For the reported `not_running` BTC worker, after a successful build, reload the
helper in the existing shell:

```erlang
l(damage_mm_funding).
%% Uses the existing shell policy; this authorizes REAL BTC sales.
damage_mm_funding:enable(RefillPolicy).
damage_mm_funding:status().
```

Production `enable/1` always uses `damage_mm_coinstore` and `damage_mm:enable/2`.
The injected `enable_with/3` entry point exists only in TEST builds and is used
by the new offline suite. It does not start a second writer.

## Persist direct routing

Merge these entries into the existing `damage` section of the configuration
actually used to boot the node. Do not create a second `damage` section.

```erlang
{mm_coinstore_proxy, direct},
{proxy_exclude, [
    "localhost",
    "127.0.0.1",
    "::1",
    ".local",
    ".lan",
    ".internal",
    "mainnet.aeternity.io",
    "testnet.aeternity.io",
    "mdw.aeternity.io",
    "api.coinstore.com",
    "coinstore.com"
]}
```

The comma after `"api.coinstore.com"` matters: Erlang concatenates adjacent
string literals, so its absence produces `"api.coinstore.comcoinstore.com"`.
The uploaded `damage_gun` matches leading-dot exclusions by suffix and other
patterns by exact match or substring. It is not a strict hostname allowlist.

The explicit MM override selects the direct adapter route. The exclusion also
applies to other `damage_gun` callers using automatic routing. Neither setting
changes operating-system VPN/routing policies or another client's explicit
SOCKS configuration. TLS peer and hostname verification remain enabled.

`application:set_env/3` changes this VM only; it does not write `sys.config`.
Even `{persistent, true}` is not disk persistence across a fresh VM boot.
Check the effective settings AFTER restarting with the saved configuration:

```erlang
#{mm_override => application:get_env(damage, mm_coinstore_proxy),
  inherited_api_route => damage_gun:proxy_for_host("api.coinstore.com")}.
%% Expected: #{mm_override => {ok,direct}, inherited_api_route => none}
```

`none` means no proxy, not a missing connection. The authenticated diagnostics
will report `{ok,direct}` for their `proxy` field. Do not disable the node's
global proxy merely to change Coinstore routing.

## Deposit larger batches, keep exchange sales small

A BTCUSDT sale spends BTC already at Coinstore; it is not an on-chain deposit.
Changing `chunk_usdt` does not fix blockchain transfer fees. Keep the existing
refill limits unless deliberately authorizing larger/faster liquidation.

The supplied preview reports 0.000877644 BTC available and a 0.0001 BTC reserve:
0.000777644 BTC remains before fees, about 50.35 USDT at that preview's
64740.785 reference. That already exceeds the displayed 2.44551072150042-USDT
shortfall. Those are the supplied snapshot values, not a current market quote.
No new node-wallet deposit is needed merely to satisfy that displayed gap.

For a later, explicitly approved batch deposit, an illustrative preparation is:

```erlang
damage_mm_topup:prepare(#{
    expected_address => <<"COPY_ADDRESS_VERIFIED_IN_COINSTORE">>,
    amount_sats => 250000,
    max_fee_sats => 1000,
    reserve_sats => 100000,
    minconf => 1,
    feerate => <<"slow">>
}).
```

This requests 0.0025 BTC with an absolute 1,000-sat fee ceiling (0.4% of the
amount). The reserve is an example, not an assessment of node liabilities.
The wrapper checks the authenticated BTC destination/deposit minimum and
requires untouched confirmed outputs to satisfy the node reserve. It does
not count Lightning channel liquidity as on-chain funding.

Larger amounts do not guarantee lower total fees. Bitcoin fees depend on
transaction size/weight and fee rate; combining many inputs can cost more.
The current selector sorts small outputs first, so review the actual prepared
fee rather than assuming a large transfer has one input. `slow` is a wallet
fee-estimation target, not a guarantee of a low fee or a confirmation deadline.

`prepare/1` reserves wallet inputs but does not broadcast. Do not auto-confirm:
review the returned amount, address and actual fee, then explicitly approve
that exact ID/hash through `damage_mm_topup:confirm/2` as previously documented.

If preparation fails its fee ceiling AFTER reserving inputs, inspect
`damage_mm_topup:status/0`. A `prepared_unverified` record with a known transaction
can be discarded via `damage_mm_topup:discard/1` before any broadcast attempt.
Do not delete the journal or blindly prepare another transaction. Confirmation
and uncertain-broadcast safeguards are unchanged by this patch.

## Sources checked

Local source: the uploaded treasury ZIP, `damage_mm_funding.erl:15-33`,
`damage_mm.erl:28-39`, `damage_mm_coinstore.erl:49-84`,
`damage_mm_topup.erl:29-64,154-198`, and uploaded `damage_gun.erl:383-410`.

External references for language and wallet behavior:
- https://www.erlang.org/doc/system/data_types.html (adjacent string literals)
- https://www.erlang.org/doc/apps/kernel/application.html (application environment)
- https://docs.corelightning.org/reference/txprepare (preparation/input reservation)
- https://docs.corelightning.org/reference/feerates (fee units and slow estimate)
- https://bitcoin.org/en/faq (fees depend on transaction size, not amount)
