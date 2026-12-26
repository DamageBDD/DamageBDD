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

## Automatic conflict resolution

The first poll after upgrading invalidates the old check keys. The EUnit
service also recognizes earlier holds recorded only in a merge check or
a queued item's history. A new local main triggers another pass. Each
candidate uses a private Git index and the original base. The worker
retries a failed queued verification on a newer main and preserves the
approved work branch. It never advances main during this scan.

ECAI checks exact examples and the ordered module list in ERM isolated
test runners. When both versions only insert distinct modules into the
same build comprehension, it retains base order, then main additions
before candidate additions at each shared position. The source for every
module must be a regular file in the proposed index. A removal, reorder,
duplicate, conflicting example or missing module prevents this inference.
The receipt includes the rule, additions and digests of the inputs and result.
No escript runs during reconciliation. A clean source proposal is available
in the private index before the worker checks a runner that depends on it.
If ECAI stops at a changed export layout, an otherwise clean three-way
draft can proceed when its entire contents already match main.

The v6 worker checks previous holds once, even on an unchanged main.
It can also replay the proposals in `apps/erm/priv/erm_work/premerge-v6.json`.
The worker checks the bundle digest against the installed code and reads
it from the pinned main commit. Each file record names the path, regular file
mode and SHA-256 digests of the base, main, candidate and result. Each edit
contains the starting line on main (one-based), a deletion count and the
replacement lines. The worker checks the result digest before creating
a preview. A conflicting local example prevents replay. These proposals
can go to EUnit but cannot grant acceptance or become human examples.

Two migrations recognize the complete ordered set of changed paths
and the Git blob IDs from the original base and candidate. Main must
also have the expected replacement files. The desktop menu keeps the
current isolated runners, suite selectors and tests. The panel resolver
keeps the current automatic workflow and its existing review history.
The worker records retained paths in the pre-merge evidence and tests
the complete preview before a queued item can return to the merge queue.
An unrecognized deletion or an edited test body still stops the replay.

The queued panel change supplies the isolated parser for future
`erm_panel:click/2` conflicts. After merging that change, build and
install the updated package and restart the user service to load the
parser. The worker never loads modules from an unverified proposal.

Run `erm work status --json` to inspect `merge_check.pending` and
`merge_check.automatic`. A zero-length verification queue can mean
that input checks are still running or unresolved paths remain.
Reinstalling the same version does not reset the check keys.

## What ECAI can reuse

The worker checks the local learning outbox and Git history for integrated
resolutions that passed scoped EUnit. Before integration, it can also use
an accepted resolution on the same main with a matching private preview
ref, input identity, parents, tree and scoped EUnit receipt.
The repository, file path, file mode and ordered base, main and candidate
blobs must match exactly. A learned answer is a proposal for testing. It
cannot grant approval. Contradictory evidence, more than 32 relevant
examples or an unresolved deletion keeps the item on hold. The worker
does not start a Codex turn. Automatic answers never become human examples.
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
