# Diagnosing a failed integration

If **Merge into main** leaves a work item queued, open **View log**. For an
isolated EUnit failure, look above the outer fail-fast message for
`ERM ISOLATED FAILURE`. The private log includes the full module name, child
exit code and up to 16 KiB from the first failing test or the end of the
startup output. Review the redacted report before sharing it.

With the updated ERM CLI, replace ITEM with the existing work item ID.

```text
erm work verify ITEM --module erm_dj_catalog_playback_tests --json
```

For a queued item this command checks the **recorded integration**. ERM
checks the stored ref and both parent commits. If the merge never produced
an integration, inspect its original failure and resolve the conflict first.
For an item in review, checked or verified state the command continues
to test the original candidate. The JSON result identifies the target,
commit, result and private log.

A diagnostic appends history only. It leaves the candidate, Codex thread,
queue and approval state unchanged. A passing module check cannot authorize
a merge. Retry **Merge into main** for normal verification on current main.

To test playback alone in a development checkout with Erlang/OTP installed,
run the following command from the repository root.

```text
escript apps/erm/test/dj_catalog_isolated/run.escript erm_dj_catalog_playback_tests
```
