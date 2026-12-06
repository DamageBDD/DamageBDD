# Node treasury: Coinstore BTC replenishment and explicit wallet deposits

This patch extends the live maker **after the client-ID reconciliation fix**. It does not replace ECAI's paper engine or introduce another BTC order writer. Nothing is enabled by installing it. No credentials, trading limits or journals are reset.

## Two different permissions

1. `damage_mm_funding`: persistently authorize limited **BTCUSDT SELL** orders using BTC already available on the node's Coinstore account. This reuses the existing supervised BTCUSDT worker, client/exchange-ID reconciliation, durable intents and post-only adapter. It cannot call the node wallet.
2. `damage_mm_topup`: operator-only, one-transfer-at-a-time **CLN on-chain wallet -> the same Coinstore BTC deposit address**. Preparing reserves inputs but does not broadcast. An exact, separately supplied approval hash is required to broadcast the prepared transaction. It never runs in response to a low exchange balance.

This is **BTCUSDT spot**, not BTCUSD, futures, or a short position. Selling the reserve converts existing BTC into USDT; it does not generate new capital or guarantee maker profitability.

## Install

Apply over the latest client-ID fix while the live maker is paused. A pause is asynchronous: wait for `enabled => false`, `busy => false`, `state => paused`, `active_orders => 0` before deployment. Do not erase unresolved orders to achieve this.

```erlang
 damage_mm:pause("DAMAGEUSDT").
 %% Also pause an existing BTCUSDT maker before repurposing its worker.
 damage_mm:pause("BTCUSDT").
```

From the repository root:

```bash
PATCH="$HOME/Downloads/damagebdd-mm-treasury.patch"
git apply --check "$PATCH" && git apply "$PATCH"
bash scripts/test_mm_treasury.sh
```

The script runs Python arithmetic cross-checks, `rebar3 compile`, and the seven MM EUnit modules. Restart the node using that successfully compiled build, preserving the state directory and `mm_coinstore_proxy` setting (in this deployment, `direct`). Do not hot-load over running cycles.

## Automatic BTC -> USDT funding

Example limits, not recommended position sizes:

```erlang
RefillPolicy = #{
    low_usdt => <<"3">>, target_usdt => <<"5">>,
    chunk_usdt => <<"1">>, reserve_btc => <<"0.0001">>,
    daily_btc_cap => <<"0.0001">>, lifetime_btc_cap => <<"0.001">>,
    max_daily_usdt => <<"10">>, cooldown_ms => 300000
}.

damage_mm_funding:preview(RefillPolicy).
```

The preview performs authenticated reads, never a placement/cancellation. It exposes the current USDT band, BTC reserve/counters, fee-buffered sizing, and the venue's minimum order value at the observed price. A one-USDT chunk can be too small for BTCUSDT: it is skipped rather than silently increased. Choose a larger cap only after reviewing the actual rules and deciding to authorize that size.

After reviewing the preview, separately authorize live selling:

```erlang
damage_mm_funding:enable(RefillPolicy).
damage_mm_funding:status().
```

The existing DAMAGE strategy can then be resumed with its saved limits:

```erlang
damage_mm:enable("DAMAGEUSDT", #{}).
```

To revoke automatic BTC selling and cancel its outstanding order:

```erlang
damage_mm_funding:pause().
```

### Band and budget semantics

- The trigger uses **settled USDT = available + frozen** for the authenticated Coinstore account. Locked buy-order collateral is not treated as money already spent. This is deliberately conservative: unrelated orders may keep the account above the trigger even when little free cash remains; this version does not attribute all frozen USDT to individual strategies.
- Below `low_usdt`, a persisted replenishment latch begins a series of small sales toward `target_usdt`. It stops at the target. Pending BTC sale proceeds and incoming deposits are **not** counted as cash.
- One post-only SELL can rest at a time, joining the rounded ask; there are no BTC BUY orders. Fees, current available BTC, reserves, lot/tick/minimums, spread, freshness and final order checks apply. Post-only offers may not fill; there is no market-order fallback.
- `chunk_usdt` is a maximum gross submitted notional per order. Expected net proceeds use the observed maker fee plus a conservative buffer. Real fill price/fee currency can differ; this is not an exact-USDT-output conversion service.
- `daily_btc_cap` and `lifetime_btc_cap` count **submitted BTC plus fee buffer**, not just fills. Charges are committed in the order journal before POST. Cancellations, rejections and uncertain sends do not refund authorization. `max_daily_usdt` is the additional gross quote-notional submission ceiling. The daily window is UTC.
- With no pending order, `cooldown_ms` limits new submissions. Repricing/expiry must terminally reconcile the previous order before another is allowed. Existing resting orders do not get submitted or charged again on each poll.
- The controller and counters survive node/process restart. `refilling`, `treasury_ready` and `refill_waiting` are observable states; the `funding`/`skipped` fields explain reserve exhaustion, cooldown, exhausted caps or exchange minima.
- Treasury funding does not raise the DAMAGE strategy's buy budget, alter its reserves or reset its daily submission cap. Raise any such limits separately and explicitly.
- Policy updates do not reset counters. Raising a daily/lifetime cap authorizes more liquidation; lowering it can cancel a resting offer.

## Explicit node-wallet BTC top-up

This implementation uses **confirmed native-SegWit UTXOs in CLN's on-chain wallet**. It does not use BTC locked in Lightning channels, close channels, pay NWC invoices, or automatically initiate swap-outs. It is not a Bitcoin Core *wallet* spend: the configured Bitcoin Core node is used read-only to validate the mainnet destination/script.

Prerequisites:
- Existing authenticated Coinstore credentials and a pinned exchange UID from the maker. All configured pinned DAMAGEUSDT/BTCUSDT identities must agree.
- Bitcoin BTC-mainnet deposit enabled, actual Coinstore deposit minimum known, no wrapped/alternate-chain BTC route or memo/tag.
- CLN mainnet and its normal rune authorized for `txprepare`, `txsend`, `txdiscard`; its read rune can use getinfo/listfunds/listtransactions.
- The existing `bitcoin` module must reach a Bitcoin-mainnet Core RPC for getblockchaininfo/validateaddress.
- Persistent local state, a single operating node, and no simultaneous manual/external wallet spends that consume the approved reserve. This is not a cross-host wallet lease.
- Only treasury-owned funds may be used: the numeric reserve is operator supplied and does **not** automatically calculate outstanding user/NWC liabilities backed by the node wallet.

### 1. Check receiving details

```erlang
damage_mm_topup:deposit_info().
```

It returns the authenticated exchange UID, BTC address, chain and deposit minimum. Independently compare the address and network with the logged-in Coinstore deposit screen. No API secret is returned.

### 2. Prepare, without broadcasting

Example values only; review the actual deposit minimum and wallet reserves first:

```erlang
damage_mm_topup:prepare(#{
    expected_address => <<"COPY_INDEPENDENTLY_VERIFIED_BTC_ADDRESS">>,
    amount_sats => 50000,
    max_fee_sats => 2000,
    reserve_sats => 100000,
    minconf => 1,
    feerate => <<"normal">>
}).
```

The function returns `{ok, #{state => prepared, id => ..., txid => ..., address => ..., amount_sats => ..., fee_sats => ..., approval_hash => ..., expires_ms => ...}}`. It selects/locks UTXOs and verifies the exact destination amount and fee against the unsigned transaction, but **does not broadcast**. Money stays in CLN until confirmation. Review address, amount and actual fee, not merely the hash.

The wallet reserve must remain in **untouched confirmed UTXOs**. It does not rely on unconfirmed change. A wallet with one large UTXO can therefore be rejected despite a large aggregate balance. It never uses `all` or closes channels to make up a shortfall. Selected inputs must be native SegWit so the unsigned transaction ID remains suitable for reconciliation.

Prepared state expires for approval after ten minutes; expiry does not silently unlock inputs. `discard(Id)` can explicitly release a known, never-broadcast transaction.

### 3. Approve the exact transaction

This is a separate command and **broadcasts real BTC**:

```erlang
damage_mm_topup:confirm(
    <<"COPY_PREPARED_ID">>,
    <<"COPY_REVIEWED_APPROVAL_HASH">>
).
```

Destination, pinned exchange UID, node wallet identity, input reservations, reserve and approval age are rechecked. A durable `broadcast_pending` record is written before `txsend`. No retry creates a new withdrawal; unknown outcomes remain blocking.

### 4. Verify exchange credit

```erlang
damage_mm_topup:status().
damage_mm_topup:refresh(<<"COPY_PREPARED_ID">>).
```

`refresh/1` reads authenticated Coinstore deposit history. `credited` requires a matching BTC mainnet transaction/output, exact amount, completed status, non-internal transfer and unlocked credit. Node broadcast visibility alone is not exchange credit. The automatic sale worker independently reads actual available Coinstore BTC, never the deposit proposal's amount.

Deposit-history polling here is **explicit**, not a background top-up job. An uncredited transfer blocks another top-up. The lookup is bounded to the latest 1,000 BTC deposits; absent or ambiguous evidence stays pending, never authorizes another send.

To release a known prepared transaction before any broadcast attempt:

```erlang
damage_mm_topup:discard(<<"COPY_PREPARED_ID">>).
```

`prepare_unknown`, `broadcast_unknown` or an unresolved discard require operator investigation of CLN/exchange records. Do not reset files or repeat `withdraw` to resolve ambiguity. The module intentionally has no force-forget or automatic funding switch.

## Ownership and integration boundaries

This patch is **node treasury**, not an account-level dashboard rollout. It uses the node's existing Coinstore credentials. Do not enable the older account-inventory auto-BTC replenisher or another BTCUSDT maker against the same exchange UID. The BTCUSDT worker can be either the two-sided maker or the treasury seller, not both; switching modes requires pause and completed reconciliation. Manual orders are not adopted or canceled merely because they share a symbol.

A dashboard can read `damage_mm_funding:status()` and `damage_mm_topup:status()`. Future mutating HTTP handlers must use node-admin authorization, CSRF/revision protections, and separate explicit broadcast approval. Never expose these operator-shell functions as unauthenticated generic RPC. No dashboard route or account-level credential migration is included in this patch.

GTC offers may remain at Coinstore while the node is offline. Local polling/expiry cannot cancel them during an outage. A functioning persistent node and external operational monitoring are still required.

## Verification and primary references

Included EUnit tests cover sizing, frozen USDT, hysteresis, one-sale journal execution, pause/restart counters, unknown submissions, wallet fee/reserve checks, approval mismatch, ambiguous broadcast, exact tx parsing, and exchange deposit evidence. The Python check is an **independent arithmetic/serialization model**, not execution of the Erlang implementation.

References checked 2026-11-16:
- Coinstore spot, deposit address/history and metadata: https://coinstore-openapi.github.io/en/
- CLN txprepare: https://docs.corelightning.org/reference/txprepare
- CLN txsend: https://docs.corelightning.org/reference/txsend
- CLN txdiscard: https://docs.corelightning.org/reference/txdiscard
- CLN listfunds: https://docs.corelightning.org/reference/listfunds

Review the bundle's VALIDATION.txt for exactly which checks ran. No live trades, wallet reservations or transfers were executed while producing the patch.
