# Rechecking blocked work and merging the ready queue

Use the same updated release for the CLI and the ERM desktop service. An
installed CLI alone leaves the worker unchanged. From the trusted checkout
check the status with `erm work worker status --json`. If it is stopped,
`erm work worker start --profile eunit` enables intake and scoped verification.
If the worker is already using a different profile, stop it and let running
checks finish before changing profiles.

The EUnit service looks through the entire ledger, including old merge
failures against the current main. Cards, filters, paused display updates
and observer terminals do not control the scan. The service checks one
candidate per poll, outside the ledger lock. A current local ECAI snapshot
prioritizes modules with fewer direct dependencies. Without a current graph
the worker checks older records first.

A clean result queues a merge-first check through the normal pool. It keeps
the same candidate, patch, worktree and chat. A previously approved queued
branch stays approved. An unaccepted proposal still needs acceptance and
queuing after verification. A real overlap waits for a change in main,
candidate or learning evidence. A busy chat or dirty tree can be checked
again after 60 seconds. An unchanged failing EUnit attempt does not repeat.
History records `merge_rechecked` or `clean_merge_queued` and the relevant
paths. Saved human decisions stay available for individual review.

## What ECAI can reuse

The worker uses the existing local learning outbox and Git history. A human
choice must have passed scoped EUnit and reached the current main history.
The repository, file path, file mode and ordered base, main and candidate
blobs must match exactly. A learned answer is a proposal for testing. It
cannot grant approval. Missing or contradictory evidence, more than 32
relevant historical integrations, or a deletion requiring a choice leaves
the decision to the reviewer. Automatic choices never become human examples.
The worker stores no extra source copies and sends no prompts to a model.

## Merge ready

Choose **Merge ready** and inspect the confirmation. Hover for the checkout,
titles, item IDs and candidate commits. The batch includes approved, queued
work from the entire checkout, including work outside a filter. The CLI
offers the same two steps.

```sh
erm work merge-ready --json
erm work merge-ready --confirm "$PIN" --json
```

Set `PIN` to the exact `pin` returned by the reviewed plan. The first command
lists `items`, `blocked` and `skipped`. It makes no merges. A changed main or
ready set invalidates confirmation. A manual resolution created after queueing
requires individual review. Let any active verifiers finish before confirming.

Each integration tests the cumulative result with scoped EUnit and advances
local main only on success. An independent conflict can be skipped. A test
failure, cancellation or unexpected movement stops the batch. Earlier
successful merges remain on main with individual history and learning jobs.
Inspect `erm work history ITEM` for details. This does not push, deploy,
release or mark learning complete. Full regression remains on **Release**.

Run the focused isolated Workbench exercise from the source root with
`escript apps/erm/test/workbench_ui/run.escript conflicts`. It uses temporary
Git repositories, a test GTK backend and a controlled verifier.
