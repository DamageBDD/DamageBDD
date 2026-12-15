# Ollama audit timeout and orphaned receipt recovery

This patch is based on the supplied `latest-ecai.tar.gz` snapshot. It fixes
managed vulnerability scans overriding the connection timeout with a cached
legacy timeout, and adds guarded recovery for reviewed `claimed`/`sent`
receipts. Completed cached responses and existing receipt history are retained.

The observed uncertain request waited exactly 180 seconds for response headers.
The old code passes the monitor timeout into the pool, overriding the connection
setting (which now displays 600000 ms). The timestamps are consistent with that
override; they do not establish when the connection setting was changed.

## 1. Disable new requests using the existing shell API

Run this in the running Damage Erlang shell. It reads the current revision,
preserves other settings and changes only the enabled flag for `ollama_pro`.
The result is a revision number, not a credentials/configuration dump.

```erlang
(fun(Enabled) ->
    S = ecai_llm_settings:status(),
    C = maps:get(config, S),
    Ns = [case maps:get(<<"id">>, N) of
              <<"ollama_pro">> -> N#{<<"enabled">> => Enabled};
              _ -> N
          end || N <- maps:get(<<"connections">>, C)],
    case ecai_llm_settings:update(
        #{<<"revision">> => maps:get(revision, S),
          <<"config">> => C#{<<"connections">> => Ns}},
        <<"operator:receipt-recovery">>
    ) of
        {ok, New} -> {ok, maps:get(revision, New)};
        Error -> Error
    end
end)(false).
```

If the update fails or its outcome is uncertain, inspect the current status.
Do not assume an old revision can be reused. Your other three connections were
already disabled; the new orphan recovery operation requires every connection
to be disabled and all leases to have drained.

```erlang
(fun() ->
    S = ecai_ollama_pool:status(),
    #{active_leases => maps:get(active_leases, S),
      receipts => maps:get(inference_receipts, S),
      nodes => [maps:with([id, enabled, inflight, oldest_inflight_ms], N)
                || N <- maps:get(nodes, S)]}
end)().
```

Wait for `active_leases => 0`. Disabling a connection lets existing requests
finish; it does not cancel them or prove remote requests did not execute. The
receipt counts do not become zero as a result of draining. A healthy discovery
probe also does not prove that generation succeeds.

## 2. Apply and validate in the full checkout

From the DamageBDD repository root, after downloading the patch:

```bash
git apply --check "$HOME/Downloads/ecai-ollama-receipt-recovery.patch" &&
git apply "$HOME/Downloads/ecai-ollama-receipt-recovery.patch"
git diff --check
rebar3 compile
rebar3 eunit --module=ecai_inference_receipt_recovery_tests,ecai_inference_orphan_recovery_tests,ecai_llm_pool_reload_tests,ecai_vuln_timeout_tests
python3 apps/ecai/test/test_inference_status_recovery_contract.py -v
```

If application fails, stop and rebase against your current source. Do not force
partial application. Once compilation/tests pass and active requests have
drained, perform a controlled restart using your existing node launch method,
keeping the provider disabled. Preserve the receipt DETS file and other state.

**Do not hot-load this pool change into running callers.** Its internal receipt
write protocol now carries a per-claim token and rejects old untagged messages.
The BEAM state record layout is unchanged, but old executing caller code is not
compatible with the new write protocol. A controlled restart makes all callers
use the new code.

## 3. Review and approve the two supplied receipts

Inspect each again after the restart, before mutation:

```erlang
ecai_ollama_pool:inference_receipt(
    <<"cb1c50d0910fda332c0bc96668eb2ca206117c9de4ad648604bef7f1563972f1">>
).
ecai_ollama_pool:inference_receipt(
    <<"2a7acebbe6aa54b06a11725eacb0bdf19bfbbb039b4d4619ec1e2bfc0683d00d">>
).
```

Your supplied results showed attempt 1 for both. If they still match those
reviewed states, and you accept another execution could consume duplicate
provider usage, approve the old `sent` receipt with the **new** API:

```erlang
ecai_ollama_pool:approve_orphaned_inference_retry(
    <<"cb1c50d0910fda332c0bc96668eb2ca206117c9de4ad648604bef7f1563972f1">>,
    1,
    accept_duplicate_inference_cost
).
```

Approve the reviewed `uncertain` receipt with the existing API:

```erlang
ecai_ollama_pool:approve_inference_retry(
    <<"2a7acebbe6aa54b06a11725eacb0bdf19bfbbb039b4d4619ec1e2bfc0683d00d">>,
    1,
    accept_duplicate_inference_cost
).
```

Success returns `retry_approved`, attempt 2, and the retained attempt-1 history.
Approval sends no inference request. With admission disabled it remains unused
until the provider is enabled again. Reinspect on any timeout/storage error;
do not blindly retry an approval whose result is unknown.

This reviews only two receipts. Other blocked receipts remain intact. Inspect
and decide on each before approving; do not bulk-delete or blanket-approve them.
For finding IDs, this bounded read-only query returns up to 100 unresolved keys
without printing cached responses or prompts:

```erlang
(fun() ->
    MS = [{{{inference_receipt, '$1'}, '$2'},
           [{'is_map', '$2'}, {'is_map_key', status, '$2'},
            {'orelse', {'=:=', {map_get, status, '$2'}, sent},
             {'orelse', {'=:=', {map_get, status, '$2'}, uncertain},
                        {'=:=', {map_get, status, '$2'}, claimed}}}],
           ['$1']}],
    case dets:select(ecai_inference_receipts_dets, MS, 100) of
        '$end_of_table' -> [];
        {Ids, _Continuation} -> Ids;
        Error -> Error
    end
end)().
```

Use `inference_receipt/1` for the returned IDs. This query is a bounded snapshot,
not an authorization or proof of completeness; repeat after reviewed records
leave unresolved states if more remain.

## 4. Resume and verify

Run the settings function in step 1 again with `(true)` instead of `(false)`.
Existing background work may immediately consume approvals. Then:

```erlang
ecai_vuln_monitor:scan_now(ecai).
```

Inspect the approved IDs again. The expected sequence is
`retry_approved -> claimed -> sent -> completed`. Calls are asynchronous with
respect to the monitor schedule: an immediate inspection may still show an
earlier state. A returned `uncertain` needs inspection of the new error detail,
not another automatic approval. After the timeout fix, managed audits use the
configured connection timeout, including changes made after monitor startup.

When a maintenance drain is required, disable admission again and verify zero
leases. Normal operation can have nonzero inflight counts; that alone is not
a blocked pipeline. `ollama ps` reports locally loaded models and cannot clear
this direct `ollama.com:443` connection or its persisted ECAI receipts.

## Recovery errors and guarantees

| Result | Action |
| --- | --- |
| `inference_admission_enabled` | Disable every configured connection and check that the update applied. |
| `{inference_not_drained, N}` | Let the N tracked requests finish, then inspect again. |
| `stale_receipt_attempt` | Inspect the receipt; the reviewed attempt has changed. |
| `{receipt_not_orphan_candidate, Status}` | The receipt changed or is not `claimed`/`sent`; inspect it. |
| `receipt_owner_alive` | A recorded owner remains alive, possibly an idle long-lived worker after a storage error. Keep admission disabled and use a controlled node restart; do not kill an arbitrary PID. |
| `receipt_owner_unverified` / `invalid_receipt_owner` | Investigate ownership; recovery fails closed. |
| `retry_approval_not_persisted` | Inspect state and storage health; do not assume the write had no effect. |

Recovery atomically checks admission, active leases, expected attempt, candidate
status and recorded ownership. Legacy receipts without an owner can be reviewed
and approved explicitly. No receipt expires automatically and age never proves
an execution was uncharged. Every new claim has a private token and owner;
late completion, failure, or release messages cannot overwrite a different
claim or remove a completed cache. Neither recovery API cancels cloud work nor
recovers a response lost upstream. These APIs are trusted BEAM operations, with
no new HTTP mutation route.

## Validation for this delivery

- Eight existing Python inference/status contract checks pass.
- All six changed/new Erlang source and test files parse with the Erlang
  tree-sitter grammar; this is syntax checking, not compilation.
- Whitespace and patch application against the original snapshot are checked.
- Fourteen new orphan-recovery EUnit cases and four timeout regression cases
  are included. Existing receipt and pool tests are updated for the guarded
  transitions and token protocol.
- Erlang/erlc/rebar3 are unavailable in the build workspace; compilation and
  EUnit have **not** run. Run the commands above in the complete checkout before
  deploying. No live Ollama request, remote cancellation, or billing check was
  performed, and no change was made to your running node.
