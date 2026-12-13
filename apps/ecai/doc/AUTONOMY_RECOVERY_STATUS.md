# Recovery is running but receipts still block scans

`healthy`, `inflight => 0` and `active_leases => 0` mean the local pool is healthy
and idle. They do not mean every historical inference receipt can be retried.
`full_automation.ready => false` is expected for a recovery-only grant.

The original controller reduced `{ok, Summary}` to `ok`, even when the entire
batch was blocked by policy. This update preserves that summary and adds actual
daily budget counters to status. It also preserves eligible overflow between
receipt-discovery pages so candidates are not silently discarded at a batch
boundary. None of these changes raises a budget or deletes receipt history.

## Check the current build without changing anything

This uses existing APIs and does not reserve budget or send inference:

```erlang
(fun() ->
    {ok, G} = ecai_autonomy_policy:active(),
    Probe = <<"diagnostic-only:",
              (integer_to_binary(erlang:unique_integer([positive, monotonic])))/binary>>,
    Context = #{action_id => Probe, workflow_id => Probe, incident_id => Probe,
                node => atom_to_binary(node(), utf8),
                provider_node => <<"ollama_pro">>},
    Admission = case ecai_autonomy_policy:check(
        maps:get(id, G), maps:get(revision, G), inference_retry, Context
    ) of
        {ok, _} -> available;
        {error, Reason} -> Reason
    end,
    #{limits => maps:get(limits, G), new_retry_admission => Admission}
end)().
```

`budget_exhausted` here means a daily ceiling prevents a *new* retry reservation.
The synthetic incident has no previous retry charge. Existing reservations can
still complete. With the default profile there are ten retries and 100 total
actions per UTC day. A lifetime `reservation_count => 11` is consistent with ten
retries plus a drain, but cannot establish today's usage by itself.

To distinguish an unretried receipt from an exhausted second attempt:

```erlang
ecai_ollama_pool:inference_receipt(
    <<"1da8bd895446315a5227995737308a6004dbe2cbe8a7bda1c859ba5054d207c1">>).
```

## Apply the status/fairness update

The patch applies over `ecai-autonomy-quickstart.zip` from the preceding delivery.
From the DamageBDD checkout:

```sh
git apply --check /path/to/ecai-autonomy-recovery-status.patch
git apply /path/to/ecai-autonomy-recovery-status.patch
```

Build with the node's normal development toolchain and perform a controlled
restart. The saved quickstart configuration loads the same grant automatically;
no new approval or setup call is required. If the patch check fails, rebase onto
your current source instead of overwriting local changes.

Then inspect:

```erlang
ecai_autonomy_setup:doctor().
```

Inside `controller.authorization.budgets`, each grant now reports
`inference_retry_daily` and `daily_actions`, each with `used`, `limit` and
`remaining`, plus `next_reset_at` in UTC. These are reservation counters, not a
provider invoice or a count of completed requests.

`controller.last_recovery` now contains counts, bounded per-receipt outcomes and
blocking/filter reasons. `last_recovery_at_ms` records when that batch finished.
It describes the most recent bounded batch, not the entire persisted backlog.

| Result | Meaning and next action |
| --- | --- |
| `status => recovered` | At least one retry was approved and none in that batch was blocked. The normal scanner still has to consume the approval. |
| `status => blocked`, `budget_exhausted` | A policy limit denied candidates. Check daily remaining counts. New daily allowance becomes available at the reported UTC reset. |
| `status => deferred`, `attempt_limit` | A receipt has reached the configured attempt ceiling; this does not reset at midnight. Inspect its error and retry history before authorizing further attempts. |
| `retry_cooldown` | The configured minimum age has not elapsed. |
| `live_owner` / `owner_unverified` | Recovery cannot treat the receipt as a confirmed orphan. Age alone does not authorize retry. |
| `provider_out_of_scope` | The receipt belongs to a provider outside the standing recovery grant. |
| `status => idle` | The last scan batch found no eligible candidate or recorded filter. This is not a guarantee of an empty backlog. |
| `status => error` | Inspect the returned reason; successful worker completion is no longer displayed as proof of recovery. |

Policy denials are journaled once per receipt/attempt/reason/UTC day to retain an
audit trail without appending the same denial every 30 seconds. Keep the existing
DETS receipts and grant identity. Restarting or repeatedly enabling setup does not
replenish retry budgets. Raising limits is a separate standing-policy change, not
a diagnostic operation.

This patch has component tests and local patch-application checks. It has not
been installed on the running node, and it does not itself prove which limit or
receipt state is currently blocking that node.

## Validation

All **174 EUnit tests across 25 modules** passed on OTP 25 / ERTS 13.2.2.5.
All 34 selected project source modules compiled with `-Werror`, with and without
`TEST`. The seven new tests cover read-only budget reporting and persistent
accounting, preserved blocked/filtered controller results, and discovery
overflow, scan limits, restart, changed scope and expired continuations. Existing
tests now also assert filtered reasons and coalesced policy-denial journal events.

The incremental patch was applied to the exact preceding quickstart source
checkpoint and every changed file compared byte for byte. These component/local
checks do not substitute for your complete OTP 28 build or a live provider test.
No target-node configuration, allowance, service or receipt was modified here.
