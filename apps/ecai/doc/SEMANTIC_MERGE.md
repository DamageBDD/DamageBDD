# ECAI semantic merge engine · v1

Give several work sessions the same snapshot. Return one feature per session, merge each against the latest accepted tree and keep collisions for review. A failed feature leaves its entire file set out of the accepted tree. Independent features can still advance.

The Erlang library runs without Git. A Python command manages private snapshots, capsules, review files and verification. It never checks out a Git branch, writes candidate code into your source directory, changes the ECAI learner's source policy or deploys a build. The target is a logical name in this private store. The existing Git-based learner and repair pipeline remain unchanged.

## Run the demo first

Use Linux, Python 3.10+ with SQLite and Erlang/OTP with erl, erlc and EUnit. No package installation or running node is required if those tools are available. The ZIP contains an apps directory. Run the commands from its parent. The patch adds the same files at the root of a DamageBDD checkout. Install just one distribution.

```bash
apps/ecai/scripts/test-semantic-merge
apps/ecai/scripts/demo-semantic-merge
```

The demo submits two wallet edits and one billing edit against the same original function. It compiles accepted candidates with erlc, checks exact bytes and inspects the collision. It runs entirely inside a temporary directory. In the full repository, you can also supply your trusted dashboard module.

```bash
apps/ecai/scripts/demo-semantic-merge --dashboard apps/damage/src/damage_dashboard.erl
```

## Start a batch

The following Bash commands assume you are in a trusted DamageBDD checkout containing the engine. Keep the state and output outside the source tree. Start with a stable directory matching the archive used to author the changes. Local uncommitted files are included. For a marked session, keep its hidden .ecai/session.json file.

```bash
TOOLS="$PWD/apps/ecai/scripts"
BATCH=$(mktemp -d "$HOME/ecai-batch.XXXXXXXX")
merge_ecai() { "$TOOLS/ecai-merge" --state "$BATCH/state" "$@"; }
merge_ecai capture --project DamageBDD --target main --source .
merge_ecai checkout --session "$BATCH/wallet"
merge_ecai checkout --session "$BATCH/billing"
```

Capture runs once per store. It prints the initial revision ID and content root. The initial alias stays fixed. Every subsequent checkout can use --at with a full revision ID. The ordinary checkout command writes only the tracked tree, while --session adds the marker used by pack. A git branch name never selects or changes files here.

After editing each session, specify the paths that belong to that feature. These paths are relative to the selected directory. The examples assume that both sessions edited the same module.

```bash
DASH=apps/damage/src/damage_dashboard.erl
merge_ecai pack --name wallet --from "$BATCH/wallet" -o "$BATCH/wallet.ecai" "$DASH"
merge_ecai pack --name billing --from "$BATCH/billing" -o "$BATCH/billing.ecai" "$DASH"
merge_ecai integrate "$BATCH/wallet.ecai" "$BATCH/billing.ecai" --preview-dir "$BATCH/preview"
```

The preview materializes only structurally accepted features. Inspect the JSON output and the new files. Without --verify the head and pending queue stay unchanged. A preview does not evaluate candidate code or test its behaviour.

### Already have patches from parallel sessions?

Use the exact base from which each patch was authored. Different patches can use different known revisions. The adapter reconstructs the proposed files on that frozen source, then the engine reconciles them with the current state. It never searches the working directory for a convenient match.

```bash
merge_ecai pack --base initial --patch "$HOME/Downloads/wallet.patch" \
  --name lightning-wallet -o "$BATCH/lightning-wallet.ecai"
merge_ecai integrate "$BATCH/lightning-wallet.ecai"
```

Use **initial** only when the source used to write the patch was the initial capture. For unmarked directories also supply --base initial or a full revision ID. Pack rejects the moving HEAD alias and a base that disagrees with a session marker. Raw patches without blob IDs can only establish matching hunk positions and context. An incorrectly labelled raw folder or patch can still replace work. Use marked sessions wherever possible.

### Verify and accept

Review all incoming code and build hooks before running a verifier. The supplied optional Rebar gate needs the full umbrella, rebar3 and its dependencies. It runs rebar3 compile followed by rebar3 eunit. You can supply your own trusted executable that also runs project-specific DamageBDD scenarios. A zero exit status means the checks passed. Keep the verifier outside candidate control.

```bash
merge_ecai integrate "$BATCH/wallet.ecai" "$BATCH/billing.ecai" \
  --verify "$TOOLS/ecai-verify-rebar" --timeout 1200
merge_ecai status
merge_ecai log
merge_ecai checkout "$BATCH/accepted"
merge_ecai diff > "$BATCH/accepted.patch"
```

Each verified feature becomes a separate revision in the private store. The verifier runs once per candidate with the full candidate as its working directory. It receives ECAI_MERGE_PARENT, ECAI_MERGE_ROOT and ECAI_MERGE_CAPSULE. It inherits host permissions and environment. **A separate directory is not a security sandbox.** For untrusted code, use a verifier wrapper that runs the build in a suitably isolated container or VM without host credentials. Keep build outputs in _build or outside the candidate. A source change or new non-excluded file during verification fails the gate.

A receipt records the parent, candidate root, capsule ID, read requirements, dependencies, merge strategies, verifier file hash, output hash, exit status and elapsed time. There is no automatic test discovery beyond what the verifier does. The store rechecks the current head inside the write transaction. A slower concurrent result against an old head must be merged and tested again.

The optional diff command emits a Git-compatible text patch from the initial snapshot to the current head. Select endpoints with --from and --to. Binary changes require checkout. If you want to use Git, check the exported patch against the intended checkout before applying it.

```bash
git apply --check "$BATCH/accepted.patch"
```

## Recovery and conflicts

- An integration with --verify persists validated inputs before running the first check. A crash before promotion leaves the accepted head unchanged for that feature. Rerun with no capsule arguments to retry the pending queue. Partial success across separate features is intentional.
- Status reports the pending IDs and reasons. Review writes only the affected files under base, current and incoming. A null hash in review.json means that version of the file was absent. Current is the head when review runs.
- For a real conflict, make a fresh session, reconcile the affected files there, package the resolved feature, verify it and dismiss the superseded pending ID. If downstream features require the old ID, repack those dependencies with the replacement ID.
- Invalid inputs, unknown roots and mismatched project or target names are rejected before queueing. Already accepted IDs are skipped. To undo a previously accepted change, prepare a compensating capsule from a fresh session using the previous revision for comparison. The old snapshot remains retrievable.

```bash
merge_ecai status
merge_ecai review "$PENDING_ID" "$BATCH/review"
merge_ecai checkout --session "$BATCH/resolution"
# Resolve files inside the new session, then pack and verify them.
merge_ecai pack --name resolution --from "$BATCH/resolution" \
  -o "$BATCH/resolution.ecai" "$DASH"
merge_ecai integrate "$BATCH/resolution.ecai" --verify "$TOOLS/ecai-verify-rebar"
# Dismiss only after checking that the replacement entered the accepted history.
merge_ecai dismiss "$PENDING_ID"
merge_ecai integrate --verify "$TOOLS/ecai-verify-rebar"
```

Commands report JSON lines. Exit 0 means success, 1 indicates at least one rejected, blocked or failed feature, and 2 indicates a usage or store error. Check per-feature outcomes even after exit 1.

## What gets merged

| Concurrent changes | Decision |
|---|---|
| Identical bytes or one unchanged side | Keep the appropriate bytes directly |
| Separate functions or arities in a module | Splice original source forms, preserving surrounding text |
| New dispatch clauses with distinct literal atom keys | Keep each group together, including guards, and retain the final catch-all |
| Two different additions for the same dispatch key | Review the named function and key |
| Direct zero-argument literal maps, exact route tuples, exports | Three-way merge by key, static route path or name and arity |
| Literal supervisor child maps | Match by id. Competing insertions in the same startup position require review |
| Moved clauses, changed macro context, conditional functions, malformed forms, unsupported dynamic expressions | Review when structural reconciliation would be required |
| Concurrent non-Erlang changes, incompatible additions or delete/modify | Review without inserting conflict markers |

The dashboard exception accepts the existing literal TPL definition in damage_dashboard and a literal template string in render_component/2. Unknown macros in a dispatcher are rejected. New functions and direct registrations at a shared insertion point have a deterministic tie break. Existing clause and supervisor ordering is significant. The engine preserves branch-local order. It does not claim all possible input permutations have identical semantics.

Use repeatable --read PATH to pin a file dependency, including expected absence. Any drift from the base prevents the feature from entering the candidate, even when its own edits could merge. Use --requires CAPSULE_ID to order features by explicit prerequisites. Use --delete PATH for intentional file removal. A missing selected source file is an error. Tests are essential for cross-function behaviour such as a retry combined with a payment. Structural checks alone cannot prove that the combination is correct.

## Erlang interface

```erlang
Path = <<"apps/ecai/src/ecai_sup.erl">>,
Result = ecai_semantic_merge:merge(Path, BaseBytes, CurrentBytes, ProposedBytes),
Plan = ecai_semantic_merge:plan(
    #{Path => CurrentBytes, <<"policy.config">> => PolicyBytes},
    #{Path => {BaseBytes, ProposedBytes}},
    #{<<"policy.config">> => PolicyBytes}
).
```

The atom absent represents a missing file. A successful merge returns {ok, BytesOrAbsent, Info}. Plan returns {ok, NewTree, Reports} or {conflict, Problems} with no partial tree. These pure APIs do no I/O, compilation or authorization checks. Erlang's scanner interns atoms. Use the CLI's short-lived Erlang process for external input and avoid passing arbitrary source to a long-running production VM.

## Data and boundaries

- The Python adapter uses only the standard library and SQLite. SHA-256 identifies individual objects, the sorted path, mode and content manifest, and canonical JSON capsules. Checksums detect inconsistent data and provide no proof of author identity. The native Erlang code performs the semantic merge. There is no elliptic curve operation or LLM decision in the merge path.
- The store includes local source bytes and can contain secrets. Keep it private. A capsule contains the full before and after bytes of every selected file. Do not share sensitive material. The CLI never sends data over the network. A verifier can use the network according to its own configuration.
- Capture regular files from a stable tree. Skip .git, .ecai, _build, node_modules, __pycache__ and .venv. Symlinks, special files, empty directories, file ownership and mode-only changes are unsupported. Preserve regular-file permission bits on existing paths. New files default to 0644. No implicit deletion. Each changed file is limited to 4 MiB and a capsule to 64 MiB.
- Patch import accepts ordinary unified diffs and a conservative subset of unquoted Git diffs. It checks coordinates, exact context, final newlines and available blob IDs. No offset search, binary patches, mail envelopes, renames, symlinks or mode changes. Export through checkout for unsupported content.
- Work against one project and one logical target per local store. Use another state directory for a separate target. The tool does not automatically ingest changes from a live Git branch. Package those edits as a feature against their exact baseline before merging later work.
