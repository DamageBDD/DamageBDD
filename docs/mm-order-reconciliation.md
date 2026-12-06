# Coinstore order reconciliation: observed V2 4003 response

## Scope

This patch is based on `latest-damage.tar.gz` supplied in this conversation,
including the auth-diagnostics and small-trades fixes. It modifies only the
live Coinstore adapter and reconciliation cycle, with offline regression tests.
No policy, credentials, proxy configuration, journal path, order namespace,
paper-engine state or account ownership changes are made.

## Confirmed defects vs. what the log cannot establish

In the supplied source, `damage_mm_coinstore:order/2` catches only lookup code
`3103`. The observed authenticated V2 response is HTTP 200, code `4003`,
message `Order Not Found`. The exception aborts reconciliation.

The cycle passes only `client_id` to that lookup, even when `order_id` is
already durably saved. `adopt/3` ignores active-order observations for existing
journal entries, so it cannot recover a missing exchange ID after a lost
placement acknowledgement.

The log does not establish whether the affected order is open, cancelled,
filled, rejected, not yet indexed, or never accepted. In particular it is not
evidence of an insufficient balance. The recorded last success is a successful
cycle, not proof that every intended order was accepted.

Public protocol reference, checked 2026-11-16:
https://coinstore-openapi.github.io/en/#get-order-information-v2
The V2 order-information endpoint documents `ordId` and `clOrdId` selectors.
Its error table documents `3103`; the narrow `4003` mapping here is grounded in
the observed response, not claimed to be in that table.

## Changes

* Add `lookup(Credentials, JournalOrder)` to prefer a saved exchange `ordId`,
  then try the original `clOrdId` only on a missing result. `order/2` remains
  the client-ID-only compatibility API.
* Classify the observed `4003` only for HTTP 200 GET orderInfo with the matching
  `Order Not Found` message. Preserve auth, transport, rate-limit and unrelated
  application errors. Missing remains `unknown`, never a terminal status.
* Match both known identifiers and immutable order fields; reject duplicate
  records, mismatched responses and backwards cumulative filled quantities.
* Recover a missing exchange ID from a matching, authenticated active record.
  An active record can retain an order reservation; it never proves cancellation.
* Persist each reconciliation result before proceeding to the next order.
* Include `pending_orders` in blocked status after cleanup, with identifiers,
  phase and lookup evidence only. No credentials or raw exchange response bodies.

The current active-order snapshot is used as a fallback only during ordinary
reconciliation. Post-cancellation refresh does not reuse that earlier snapshot
as terminal evidence.

## Apply and recover

First in the running DamageBDD shell:

```erlang
damage_mm:pause("DAMAGEUSDT").
damage_mm:status("DAMAGEUSDT").
```

Confirm `enabled => false` before deployment. Pause requests cancellation of
strategy-owned orders but `cleanup => pending` means some outcomes are still
unconfirmed; it does not mean all exchange orders are gone.

In the repository root:

```sh
git apply --check ~/Downloads/damagebdd-mm-order-reconciliation.patch &&
git apply ~/Downloads/damagebdd-mm-order-reconciliation.patch &&
rebar3 compile &&
rebar3 eunit --module=damage_mm_order_lookup_tests,damage_mm_tests,damage_mm_auth_tests,damage_mm_small_tests
```

Restart the node after a successful build/test run. The saved pause remains
in force and the worker reconciles existing intents using the corrected lookup.
Check:

```erlang
damage_mm:status("DAMAGEUSDT").
```

When paused reconciliation succeeds (`state => paused`, `active_orders => 0`),
resume with the existing saved limits, without supplying a new budget:

```erlang
%% Authorizes real automatic quoting again under the saved policy.
damage_mm:enable("DAMAGEUSDT", #{}).
damage_mm:status("DAMAGEUSDT").
```

If still blocked, inspect `pending_orders` from status. Missing on both lookup
selectors with no active evidence deliberately remains blocked. Do not delete
or reset the journal, forget the order, loosen funding limits, or blindly
resubmit it. Resolving a genuinely unknowable old submission requires verified
exchange/order history; this patch does not invent that evidence. It does not
implement an operator override that silently releases such reservations.

No live orders, authenticated exchange requests or node administration were
performed while preparing the patch.

## Commit

```sh
git add -- apps/damage/src/damage_mm_coinstore.erl \
  apps/damage/src/damage_mm_cycle.erl \
  apps/damage/test/damage_mm_order_lookup_tests.erl \
  docs/mm-order-reconciliation.md
git diff --cached --check
git commit -m "fix(mm): reconcile Coinstore orders using durable exchange IDs" \
  -m "Handle observed V2 4003 lookup absence without releasing uncertain intents; recover IDs from active orders, persist reconciliation progress and expose pending reservations."
```

## Validation limits

Patch application and exact-file round-trip verification against the uploaded
archive passed. An Erlang lexer check found no lexical errors in the changed
Erlang files. Neither is an Erlang compiler or runtime test.

Erlang/OTP and rebar3 are unavailable in the preparation environment. Attempts
to install the runtime were blocked by network/DNS access. The included EUnit
regressions and the existing suite MUST be compiled and run in the repository;
no EUnit pass or live recovery is claimed here.
