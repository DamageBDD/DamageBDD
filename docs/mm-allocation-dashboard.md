# Node treasury allocation: one call and dashboard

This extension applies **after the treasury patch and funding-enable fix**. It adds
explicit one-shot CLN on-chain BTC allocations to the authenticated Coinstore
account already pinned by the live maker configuration. It does not automatically
fund users, enable BTC sales, change quoting budgets, or expose wallet credentials.

## Install

From the DamageBDD repository root:

```bash
PATCH="$HOME/Downloads/damagebdd-mm-allocation.patch"
git apply --check "$PATCH" && git apply "$PATCH"
bash scripts/test_mm_allocation.sh
```

Only deploy after compilation and tests succeed. Restart the node using the
updated build to load the new HTTP routes, sidebar entry and supervised credit
monitor. Keep the state directory, maker journals, existing top-up records and
proxy configuration intact. Do not interrupt an in-flight wallet RPC during
upgrade. A known prepared transaction can be explicitly discarded first.

The Coinstore-only direct route remains a boot configuration setting:

```erlang
{mm_coinstore_proxy, direct}
```

The patch does not alter networking or silently bypass a proxy. The existing
CLN wallet and Bitcoin Core mainnet address-validation connections are required.
The Coinstore account must match the saved DAMAGE/BTC maker UID pins. No pin is
reset or guessed by this extension.

## One call

Read-only example (no reservation and no broadcast):

```erlang
damage_mm_topup:allocate(#{
    amount => {sats, 250000},
    mode => preview,
    reserve_sats => 100000,
    max_fee_sats => 1000,
    max_fee_bps => 50,
    feerate => <<"slow">>
}).
```

The preview fetches the authenticated deposit address and account identity,
validates the Bitcoin mainnet destination, reads eligible CLN on-chain outputs,
and returns the amount, funding basis and fee ceiling. It does not estimate an
exact transaction fee: that is available only after preparation.

**The following call authorizes a real BTC transfer.** It fetches the address,
prepares and verifies the transaction, then broadcasts once within the limits:

```erlang
damage_mm_topup:allocate(#{
    amount => {sats, 250000},
    mode => send,
    request_id => <<"coinstore-treasury-001">>,
    reserve_sats => 100000,
    max_fee_sats => 1000,
    max_fee_bps => 50,
    feerate => <<"slow">>
}).
```

Alternative `amount` values (choose ONE):

| Amount | Meaning |
|---|---|
| `{sats, 250000}` | 250,000 satoshis |
| `{btc, <<"0.0025">>}` | The same 250,000 satoshis |
| `{percent, 10}` | 10% of the calculated allocatable on-chain budget |
| `{percent, <<"12.5">>}` | 12.5%, calculated without floating point |

A two-argument convenience form is also available:

```erlang
damage_mm_topup:allocate({btc, <<"0.0025">>}, #{mode => preview}).
```

Decimal BTC/percent values must be strings or binaries, not Erlang floats.
Sub-satoshi BTC inputs are rejected rather than rounded into a different amount.
A percentage is between 0 (exclusive) and 100 (inclusive), and its resulting
amount is rounded DOWN to whole satoshis. Below-minimum deposits are rejected;
the requested amount is never silently increased.

### Options and defaults

| Option | Default | Meaning |
|---|---|---|
| `amount` | required | `{sats, N}`, `{btc, Decimal}`, or `{percent, Decimal}` |
| `mode` | `preview` | `preview`, `prepare`, or `send` |
| `request_id` | required for prepare/send | Stable opaque ID for one allocation intent |
| `reserve_sats` | 100000 | Minimum kept in untouched, confirmed unreserved outputs |
| `max_fee_sats` | 1000 | Absolute network fee cap |
| `max_fee_bps` | 50 | Relative fee cap; 50 = 0.5% of the transferred amount |
| `minconf` | 1 | Minimum input confirmations |
| `feerate` | `<<"slow">>` | `slow`, `normal`, or an explicit positive `Nperkw` string |

Defaults and examples are not a recommendation for the node's financial
allocation. Set the reserve to cover obligations to users and other services.
This wrapper does not compute customer liabilities or an automatic daily wallet
spending allowance.

Both fee constraints apply:

```
effective_fee_cap = min(max_fee_sats, floor(amount_sats * max_fee_bps / 10000))
```

For 250,000 sats, a 1,000-sat absolute cap and 50-bps relative cap permit at most
1,000 sats (0.4%). The exact deposit output remains 250,000 sats; fees are extra.
If the prepared fee exceeds the cap, nothing is broadcast. Its known transaction
and fee remain visible in `prepared_unverified` and can be discarded.

### Percentage and reserve semantics

The percentage base is the selected compatible on-chain input capacity, minus
the absolute maximum fee allowance. It excludes channel funds, reserved outputs,
unconfirmed outputs, unsupported spending scripts, and whole outputs that must
remain untouched to protect the reserve. The percentage therefore does not apply
to all assets reported by the node wallet.

The allocator prefers larger eligible outputs and skips those that would consume
the reserve. It uses at most 100 inputs. This is a deterministic feasible selection,
not an exhaustive optimal coin-selection solver. The preview reports the resulting
`input_capacity_sats` and `percentage_base_sats`.

**Change is not counted as an untouched confirmed reserve.** A wallet containing
only one large output can have zero allocatable capacity while a nonzero untouched
reserve is required. Do not reduce a reserve merely to suppress that error. The
original manual `prepare/1` interface retains its existing selection behaviour.

### Retries and uncertain results

Reuse the SAME request ID and limits when retrying the SAME allocation. Successful
replays return the existing operation; they do not send another transaction. The
resolved percentage amount, account and address are durable and not recalculated
on a retry. A changed payload with the same ID returns a conflict.

Use a NEW request ID only for a separately intended transfer after the previous
one is credited or discarded. An unresolved existing top-up blocks a new one.
This is node-local serialization, not a multi-host wallet spending lease. Keep one
allocation writer/node for this wallet and protect the persistent state directory.

An authentication failure before any wallet attempt may be retried with the same
request ID. Unknown prepare/send outcomes are not retried automatically. Missing
or corrupted state after a recorded attempt blocks the operation. Never delete
receipts or journals to make a retry go through.

`mode => prepare` stops with reserved inputs and an exact fee. The original
`confirm/2`, `discard/1`, `refresh/1`, and `status/0,1` remain supported. Old manual
preparations without allocation metadata retain their existing approval hashes.

## Dashboard

Open **Dashboard → Node administration → Treasury allocation**, or visit:

```
/dashboard/node/allocation
```

The page uses the existing node-admin session policy. A wallet-only or ordinary
account session does not gain access. It is a node treasury allocation screen,
not the future account-scoped exchange credential/strategy interface.

Flow:

1. Choose sats, BTC or percentage and the reserve/fee constraints.
2. **Preview allocation** fetches read-only information. No inputs are reserved.
3. **Prepare & review exact fee** creates an unsigned transaction and reserves its inputs.
4. Review account, destination, amount, actual fee and expiry, check the approval box,
   then click **Approve & send BTC**.

The browser cannot submit `mode=send` through its preview/prepare endpoints.
Confirmation requires the saved operation ID, its exact approval hash, and an
explicit approval flag. Every action is admin-authorized server-side, uses the
existing CSRF policy, and rejects unknown fields/arbitrary destinations. Pages and
JSON are no-store. Remote strings are rendered as text, not HTML. API credentials
are never sent to the browser. Only an opaque request ID is kept in session storage.

The page can also discard a known unbroadcast preparation, check exchange credit,
and show existing BTC replenisher/DAMAGE maker status. It does not enable or change
those trading policies. Reloading the page recovers the current operation without
replaying a send. No transfer is initiated by opening the page or polling status.

API endpoints:

```
GET  /api/admin/mm/allocation/status
POST /api/admin/mm/allocation/preview
POST /api/admin/mm/allocation/prepare
POST /api/admin/mm/allocation/confirm
POST /api/admin/mm/allocation/discard
POST /api/admin/mm/allocation/refresh
```

POST requests require JSON and `X-Damage-Settings-Action: 1`; the existing Origin
check also applies. The node-admin gate runs before dispatch. No CORS permission
or account-level authorization shortcut is introduced.

## Completing the funding loop

After a broadcast, the supervised `damage_mm_topup_monitor` checks exchange
credit every 60 seconds, with one bounded read-only task in flight. It restores
this monitoring from the existing top-up journal on node restart.

```
Explicit wallet allocation
  -> verified transaction broadcast
  -> awaiting exchange deposit
  -> authenticated Coinstore deposit credit
  -> existing available BTC balance
  -> previously enabled BTCUSDT replenisher
  -> USDT available to the DAMAGE maker under its saved policy
```

A broadcast or a wallet-observed transaction is NOT enough to mark exchange
credit. The existing deposit-record checks remain in force. The monitor never
prepares, confirms or sends BTC, and it does not initiate another top-up when
funds run low. An already-enabled replenisher uses actual exchange balances on
its normal cycle. This extension does not enable BTC selling, alter BTC sale caps,
change DAMAGE buy budgets, or guarantee that post-only offers fill.

Monitor through the dashboard or:

```erlang
damage_mm_topup:status().
damage_mm_topup_monitor:status().
damage_mm_funding:status().
```

## Tests and validation boundary

Run `bash scripts/test_mm_allocation.sh` in the full repository. It compiles and
runs the new allocation/HTTP-schema EUnit suites alongside existing top-up and
funding tests. No test is designed to contact the live exchange or wallet.

Optional offline browser fixtures:

```bash
python3 scripts/test_mm_allocation_ui.py
```

Requires Playwright plus Chromium (`CHROMIUM` may select an executable). The test
mounts the real HTML/CSS/JavaScript on an offline fixture with mocked responses;
it is not an end-to-end test of Cowboy authentication or CLN/Coinstore.

The delivery environment lacks Erlang/rebar3. EUnit and full-node integration
have NOT been run here. JavaScript syntax, the offline browser flows, independent
integer-policy checks, static boundaries, and patch round-trip checks were run.
No live funds were reserved or transferred.

## Suggested commit

```bash
git add -- apps/damage/src/damage_app.erl \
  apps/damage/src/damage_mm_allocation*.erl \
  apps/damage/src/damage_mm_topup.erl apps/damage/src/damage_mm_topup_monitor.erl \
  apps/damage/src/damage_mm_sup.erl \
  apps/damage/priv/templates/ui/dashboard/sidebar.mustache \
  apps/damage/priv/ui/treasury-allocation \
  apps/damage/test/damage_mm_allocation*.erl \
  scripts/check_mm_allocation.py scripts/test_mm_allocation.sh scripts/test_mm_allocation_ui.py \
  docs/mm-allocation-dashboard.md
git diff --cached --check
git commit -m "feat(treasury): add bounded one-shot BTC allocation and admin dashboard"
```

Review the staged diff. Do not commit runtime journals, credentials, prepared
transactions, generated BEAM files, or the synthetic browser screenshot.

## External interface references

- Core Lightning txprepare: https://docs.corelightning.org/reference/txprepare
- Core Lightning listfunds: https://docs.corelightning.org/reference/listfunds
- Coinstore deposit and account interfaces: https://coinstore-openapi.github.io/en/

These document external interfaces, not proof that this node's credentials,
wallet balance or exchange deposit are currently available.
