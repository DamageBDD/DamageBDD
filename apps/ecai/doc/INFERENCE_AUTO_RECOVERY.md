# Bounded automatic inference recovery

`ecai_inference_recovery:run(Grant, WorkflowId)` discovers persisted blocked receipts and approves a bounded retry under an installed owner grant. It returns `{ok, Summary}` or `{error, Reason}`. Approval does not itself send a provider request: the normal audit/repair workflow must encounter the same request again. A timeout or dead local owner does not prove the remote provider stopped; the grant must explicitly accept possible duplicate inference cost.

Call `ecai_inference_recovery:reconcile/0` on every controller tick, including when no grant is active. This completes an interrupted temporary admission change without authorizing new inference. The worker is serialized per BEAM node. Its private DETS checkpoint resides under the configured `autonomy_state_root` in `inference-recovery/recovery.dets`.

The installed grant needs `scope.node = atom_to_binary(node(), utf8)`, `actions.inference_retry = true`, and the recovery settings below. Provider connection IDs are separate from the Damage node identity. All settings use atom keys in the Erlang grant map.

| Recovery key | Default | Meaning |
| --- | --- | --- |
| `enabled` | `false` | Enable this worker's retry approvals. |
| `provider_nodes` | `[]` | Explicit nonempty allowed provider IDs when enabled, for example `[<<"ollama_pro">>]`. |
| `accept_duplicate_inference_cost` | `false` | Required acknowledgement for retrying ambiguous provider execution. |
| `max_per_run` | `10` | At most 1–100 eligible receipts per run. |
| `max_scan_per_run` | `1000` | At most 1–10000 matching receipt summaries examined per run. |
| `max_attempts_per_receipt` | `2` | Total attempt ceiling, 1–10; attempt 1 may be approved once with the default. |
| `min_retry_age_ms` | `60000` | Cooldown, 0–86400000 ms; never evidence that a live owner is orphaned. |
| `drain_orphans` | `false` | Also recover `sent`/`claimed` receipts with a dead or legacy absent local owner. Requires `actions.inference_drain = true`. |
| `drain_timeout_ms` | `900000` | Wait bound, 1000–3600000 ms, for existing leases to finish. |
| `poll_interval_ms` | `1000` | Drain poll interval, 100–5000 ms. |

The policy service durably enforces `limits.inference_retry_daily` (default 10), `limits.inference_retry_per_incident` (default 1), and the shared `limits.daily_actions` limit. The receipt ID is this worker's stable incident identity. Source or prompt changes that create a distinct receipt are distinct incidents here; the separate repair-generation gate uses the finding fingerprint across source versions. Repeated reservations for the same receipt attempt reuse their original workflow/action context. Policy counters survive grant revisions. A policy, journal, or private-store failure prevents further approvals.

`uncertain` receipts need no pool drain. For orphan `sent`/`claimed` receipts, the worker reserves the retry first, then separately authorizes a temporary **all-provider** admission drain. It does not kill active workers. Approval requires all configured connections disabled, no active leases, the same receipt attempt, and a dead or absent legacy owner; the pool checks these conditions atomically. Live local owners and unverified remote owners are excluded regardless of age. The pool's per-claim token fences late writes from previous attempts. No receipts or inference history are deleted.

Before changing admission, a durable checkpoint and journal intent record the original configuration, revision and unique actor. Restoration requires the exact owned revision, configuration and actor, and uses the settings service's revision compare-and-swap. The existing implicit BDD route default is materialized when comparing baseline configurations. A newer operator edit is preserved and a restoration-conflict event is recorded. An interrupted restore is reconciled from its checkpoint. Cleanup may restore a previously authorized drain after grant expiry/revocation; it cannot grant another retry.

`ecai_ollama_pool:inference_receipts(#{limit => 50, statuses => [uncertain,sent,claimed], continuation => start})` returns bounded public summaries and an opaque continuation. It exposes owner liveness classification but no owner PID, claim token, prompt or response. The controller persists its cursor for fair scanning and restarts a stale cursor after a pool restart. This is a live best-effort scan, not a consistent database snapshot.

Operational limits: blocked leases are allowed to finish or time out; this worker never force-clears them. Temporary all-provider drains can pause chat and other roles, so enable orphan draining only with that node-wide permission. An acknowledgement means another provider charge is acceptable within the reserved budget, not that the previous invocation was cancelled.

## Automatic repair generation admission

When `ecai.autonomy_enabled = true`, the existing patch manager also requires the installed grant's `actions.repair = true` and matching `scope.node` / `scope.repo_root` before automatic generation. `limits.repair_per_incident` defaults to 2. Here the incident is the finding fingerprint, so changing a model, source version, or retry counter does not reset the incident budget. Each source version/retry counter gets a stable action reservation; repeated manager ticks reuse it.

One reservation permits at most one candidate generation. Autonomous worker options pin the repository and cap the existing worker's attempt limit at its current resume attempt, with no format-correction bonus. The normal persisted repair retry lifecycle still applies. Unavailable, revoked, exhausted or unauditable authority parks the repair for later ticks. A fresh policy check and journal intent precede worker proposal. Missing source provenance, protected target paths, and conflicting explicit repository options fail closed. Existing explicit `ecai_patch_sup:propose` calls remain the manual path; with `autonomy_enabled = false`, automatic dispatch retains its prior behavior.
