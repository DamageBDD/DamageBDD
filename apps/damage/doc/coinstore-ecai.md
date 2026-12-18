# Review and optimize DAMAGE/USDT quotes

Apply this change after the live-hold update. Keep the existing local journal and UID pin. Back up the maker state while paused. Compile and deploy all changed modules together, including the billing changes, on the same OTP version used by your release. Applying the patch leaves the saved enable flag unchanged. A previously enabled worker can start on boot.

## First run

Check the account, billing and actual remaining submission allowance before choosing a policy.

```erlang
damage_mm:live_status().
price_feed:billing_status().
{ok, Review} = damage_mm:optimize().
maps:with([last_trial, public_mid_band, blockers, gross_budget,
           limits, starter_limits, search], Review).
damage_mm:advise(Review).
```

The optimizer reads the pinned account, orders, market rules, reference and local state. It never invokes a model, configures a worker or submits an order. The report contains account amounts. Keep it private. The ECAI digest and P-256 point identify a report for comparison and catch accidental edits. Anyone can recompute them. They provide no market authentication or trading authority.

- `last_trial` reports the last closed, verified pair and its fills. A successful visibility check at 0.00429 / 0.04599 still has zero principal in the midpoint band. The last sample cannot establish continuous visibility.
- `limits` evaluates the requested or saved policy. With depth enforcement off the diagnostic threshold is 1.95 USDT per side. `starter_limits` models the small native profile on the same journal. Neither changes live budgets.
- `gross_budget` limits combined DAMAGEUSDT submissions to 200 USDT, including the modeled fee allowance. It applies to one-shot pairs, holds, ordinary quoting and replacements through the supervised worker. It excludes BTC, external writers and wallet activity. Inventory losses, trading fees actually assessed and realized profit require separate accounting.
- `search.best` is `none` unless a complete candidate passes. Check `blockers`, `search.reason`, `search.rejections` and `limits.necessary_condition_failures`. A successful result is for human review only.

## Which limits bind

The journal stores each buffered charge before the placement request. A local veto before submission can restore the old state. Cancellations, refusals, timeouts and zero fills retain the debit. On upgrade, the seed is the last recorded UTC day's submitted principal plus an estimated 0.4% buffer. Earlier cleared days and exact historical fees cannot be recovered. The cumulative limit survives UTC rollover, policy changes and restarts. Preserve the journal and use one writer. There is no automatic reset.

For two trials of 232.17 DAMAGE at 0.00429 and 20 at 0.04599, the combined principal is 3.8316186 USDT. If those were the only recorded submissions, the seed is 3.8469450744 USDT. The 4 USDT starter daily limit has 0.1683814 USDT of principal left that day. A 1.95 USDT target per side needs at least 3.9 USDT of principal. The worker also applies separate daily buy and sell debit limits. A new UTC day restores daily allowances only.

The 201 USDT per-side diagnostic requires at least 402 USDT in combined principal. Even with sufficient funds, the cumulative ceiling excludes that plan. The available USDT and the modeled submission allowance are separate quantities. The optimizer never sells BTC, transfers balances or raises order caps.

## Keep billing independent

A local maker can affect the public BTC or DAMAGE ask used in a Lightning conversion. During live quoting the default spot path rejects conversions. It also rejects uncertain or corrupted maker state, pending cleanup, stale and future samples. Once paused and clear, allow a full successful ticker refresh with unchanged maker state. The ordinary polling interval is ten minutes. Standalone hosts without maker files still accept fresh spot samples. Local state cannot detect other hosts or exchange-side writers.

For uninterrupted service, set an independently reviewed fixed tariff on **every** billing host before quoting. Use the `damage` application setting `billing_sats_per_damage`, expressed as an integer or decimal binary of satoshis per whole DAMAGE, positive and at most 100000000. The tariff applies to new execution quotes, NFT checkouts and token conversions. It has no automatic market adjustment. Review the financial effect and monitor it separately. A tariff cannot be a trading reference.

The following Erlang function accepts your approved rate. Persist the same setting through your normal release configuration for restarts. Check both rounding and the invoice minimum before serving traffic.

```erlang
SetTariff = fun(Rate) ->
    ok = application:set_env(damage, billing_sats_per_damage, Rate),
    {price_feed:billing_status(), price_feed:execution_quote(1, 1)}
end.
```

An invalid setting disables conversion. With a valid fixed tariff the service uses integer arithmetic. Execution quotes round to the nearest satoshi and apply the configured minimum. NFT quotes round up. Credit invoices need a positive whole amount of DAMAGE. Missing usable pricing returns a service error before issuing a new credit invoice. The CLN credit label namespace is reserved for server-generated amounts. Previously issued CLN credit labels retain their units. Check any legacy LND settlement logged for credit review against the actual wallet and transfer records before taking action. The legacy encrypted memo handler needs the existing decryption implementation, which is absent from this source snapshot.

## Optional local ECAI model

Use a trusted, cloud-disabled Ollama instance on 127.0.0.1 port 11434. A loopback address alone cannot guarantee that a server never forwards requests. The client uses direct local transport and no API key. The catalog command reads tags only. Verify the installed name and full digest independently before selecting it.

```erlang
damage_mm_advisor:local_models().
```

Each returned entry has exactly `model` and `model_digest`. To enable the advisor for this VM, bind the reviewed entry to `Pin` and run the following. Persist the same map under the `damage` application if desired.

```erlang
application:set_env(damage, mm_advisor, Pin).
damage_mm:advise(Review).
```

To disable it, use `application:unset_env(damage, mm_advisor).` The advisor rechecks the local GGUF tag and digest on each eligible request. It sends only six boolean flags and fixed finding text with numeric IDs. It accepts one complete permutation of the IDs. It never sends balances, identifiers, source files or prices. Model text is discarded. Missing or changed models, a single finding, invalid output, client errors and a five-second timeout use deterministic ordering. The trading worker has no inference dependency. The advisor does not retry paid requests or modify audit receipts.

## Evaluate an independently sourced profile

Follow [the native feed instructions](coinstore-native.md) for fresh independent observations and reviewed price bounds. The operator is responsible for authenticating the sources and ruling out duplicates and self-trades. A wide public spread, a stale trade or two copies of one feed cannot establish a reliable price. No model creates observations.

```erlang
ReviewProfile = fun(File, Sources, Floor, Ceiling) ->
    {ok, Policy} = damage_mm:native_profile(File, Sources, Floor, Ceiling),
    {ok, Result} = damage_mm:optimize(Policy),
    case maps:get(search, Result) of
        #{best := #{tuning := Tuning}} ->
            {Result, damage_mm:depth(maps:merge(Policy, Tuning))};
        _ -> Result
    end
end.
```

Search uses one market snapshot, a maximum public spread of 500 bps, the saved or proposed level count as a maximum, and integer half-spreads from the configured floor through 74 bps. It preserves spacing, reserves, the fee floor, maximum inventory and price bounds. The live planner computes quantities in integer lots. The primary score is the smaller side's USDT principal within ±2% of the validated reference. Ties prefer lower gross exposure, then tighter spreads. The winning result goes through the worker's depth preview again. A 20% one-sided fill stress test describes a hypothetical move relative to holding. It cannot predict fills or profits.

Recurring DAMAGE policy updates require depth enforcement. Midpoint and independent modes require a spread ceiling at most 500 bps. The existing short-lived fixed-reference path retains its expiry requirement. Previously saved policies are still readable for pausing and cleanup. Do not re-enable a legacy wide midpoint. Review the full merged policy and current risk checks separately before any live decision. No optimizer or advisor command grants approval or changes trading state.
