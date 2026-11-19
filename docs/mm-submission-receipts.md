# Preserve placement outcomes; do not infer rejection from absence

## Scope

This patch changes only the live Coinstore adapter and cycle plus an offline test.
It applies to the treasury/client-ID-fixed source used by the funding-enable and
allocation patches. It does not modify allocation, routing, configuration,
budgets, account pins, adoption criteria, or rejection-code allowlists.

`place/2` now retains the bounded/redacted error information that `request/4`
already produces, instead of dropping its message and request context. The cycle
persists a receipt in the order's `submission` field and in `last_submission`
before subsequent reconciliation. Acknowledged venue IDs are saved with the
receipt. Explicitly classified rejections release the intent as before, but
retain `last_submission`; daily/lifetime submission charges are not refunded.
The second element of `{rejected, Reason}` can now be a sanitized reason tuple,
not only a code binary. The updated cycle accepts both formats.

Blocked status includes the per-order receipt and the most recent submission
receipt. A receipt is NOT a terminal order confirmation. Unknown replies,
duplicate-order errors, transport failures and malformed acknowledgements stay
unresolved. There is no retry of the POST and no release based on absence.

A node/worker kill between the POST and the receipt write can still lose the
response. Existing records with no receipt show `submission => not_recorded`.
This is a reporting improvement, NOT reconstructed evidence of rejection.
`last_submission` is one bounded latest receipt, not a full order/fill ledger.
The per-order receipt remains attached while that intent remains outstanding.

## Existing BTC intent

The reported trade probe found zero relevant records, scanned one older trade,
and explicitly reported `completeness => not_established`. The active order with
price 75000 and quantity 0.00325 is unrelated to the missing 0.000015 BTC SELL at
64576.55. Neither observation establishes the missing submission's final state.
Do not delete the journal, adopt the unrelated order, cancel account-wide, or
mark the missing intent rejected automatically. Keep BTC funding paused.

Use the accompanying incident text with Coinstore order history/support to
obtain submission/order evidence, including rejected and unfilled canceled
orders (which are not executions). Any positive match must identify the same
account and request, not merely economic terms. A terminal status with positive
fills requires accounting for those fills. A rejection/non-acceptance confirmed
by Coinstore needs an explicitly audited per-intent resolution; this patch does
not implement an administrative override or state-reset command.

## Install

The BTC worker is already paused in the reported session. Keep it paused.
Apply from the repository root, then test before restarting the node:

```bash
PATCH="$HOME/Downloads/damagebdd-mm-submission-receipts.patch"
git apply --check "$PATCH" &&
git apply "$PATCH" &&
bash scripts/test_mm_submission_receipts.sh
```

After passing the build/tests, restart using the updated build and keep the
existing journals and configured direct Coinstore routing. Do not use a new
state directory. BTC remains disabled; other previously enabled strategies keep
their saved enable state. This patch itself does not enable trading.

```erlang
damage_mm_funding:status().
```

The old missing intent should still be blocked, with `submission => not_recorded`.
A different value is only expected when genuine receipt evidence already exists.

## Validation and limits

The authoring environment has no Erlang runtime. Compilation and EUnit have
NOT run here. Thirteen offline EUnit cases are included; the test script also
runs the existing reconciliation, client-ID, funding, auth and sizing suites.
Patch application, exact source round-trip, reverse application and whitespace
checks are performed in a fresh temporary repository. No authenticated exchange
calls, wallet operations or live orders are performed during authoring.

Tests use a fake adapter, temporary files under /tmp and synthetic request data.
The current incident's history has NOT been independently verified.

## Reference

Coinstore's official API describes active orders, order lookup and the user's
latest executions as different operations:
https://coinstore-openapi.github.io/en/
