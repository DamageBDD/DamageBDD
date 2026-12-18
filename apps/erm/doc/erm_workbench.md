# ERM Workbench

Keep each ChatGPT conversation on a separate branch. Describe the task once.
ERM records the original request, creates a branch from the current **committed
local main**, and exports a manifest with a unique reply token. Workbench
never pushes a branch, rebases it or deletes stale work automatically.

## First use

Use a trusted local Linux checkout, Git 2.38+ with a configured identity and
Erlang/OTP 27 or later. Rebuild and reinstall the [userspace release](erm_cli.md)
after updating the source. The installed `erm` launcher uses the host
`escript` to start the release's bundled ERTS. Its CLI and the GTK worker
share the same Erlang command and ledger modules. You can use the CLI
without a desktop session.

Before upgrading, close previous Workbench instances and back up the Git
common directory and worktrees while idle. Restart the desktop service
after installing so it also runs the new code. The first repository command
imports an existing checkpointed `ledger.sqlite` into `ledger.etf` and
keeps the original database intact. Do not use both versions on the same
checkout. A pending SQLite journal, a nonempty WAL, an unsupported layout
or a subsequent change to the old database stops the operation. Let the old
application finish and checkpoint any outstanding work before upgrading.
Never remove journal files to override a failed import.

Check existing work with `erm work status` before creating a new item.
Existing IDs, patches, worktrees and verification history carry over.
For a repository that uses Rebar, prepare the dependencies as described
under [Build isolation and tests](#build-isolation-and-tests).

```text
erm work new "Restore recent panel windows after restart" --app erm --export
```

The output includes the checkout and archive paths. The default scope is
`apps/erm`. Use `--app damage`, `--app ecai` or another single umbrella app.
Starting a work item leaves any staged changes and local edits behind. Review
the archive before sharing. It contains the request and committed regular
files under that app. Common key files, environment files, private key blocks,
Git dotfiles and links are excluded. This filter cannot identify all secrets.
The excluded paths and exported blob IDs are in `ERM-WORKITEM.json`.

Send the archive to the coding conversation and ask it to follow `REQUEST.md`.
Save the reply as a plain Git patch. Replace ITEM with the task ID from
`erm work status --json` or the quoted request. Run each command after the
previous one succeeds.

```text
erm work import /absolute/path/reply.patch --to ITEM
erm work prepare ITEM
erm work review ITEM
```

Check the diff. The candidate commit is private under `refs/erm/candidate`.
Git applied the patch in a disposable index. Neither the real index nor the
checkout changed. Review the whole diff, including deletions and build scripts.
Reply headers are routing hints that must match the local export. Anyone with
the archive can copy them. They do not authenticate a contributor.

```text
erm work verify ITEM --profile eunit
erm work accept ITEM
erm work queue ITEM
```

Accept advances just the managed branch. The `check` profile performs a
structural check only. Merging requires a successful `compile` or `eunit` run. Queue records a pending integration. Return to your clean
main checkout and select the request to integrate. Keep other Git operations
out of these checkouts during verification and integration.

```text
erm work merge ITEM --profile eunit
erm work learning
```

The explicit merge command serialises integration with a repository lock. It
constructs a two-parent merge against current main, checks scope, tests that
exact commit and fast-forwards clean main only on success. A concurrent ERM
invocation reports busy. External Git clients do not share this lock. There is
no automatic queue drain. Each successful integration creates one local
learning record. No patch reaches a remote through this command.

## Recall and naming

```text
erm work "fix the panel disappearing after restart"
erm work "continue the panel fix"
erm work find 'clock'
erm work rename ITEM --title 'Panel recovery'
erm work status
erm work next
erm work doctor
```

A quoted request creates an item. A request beginning with *continue* or
*resume* searches. Use explicit verbs for everything else. Search uses words
from the request, aliases, titles and ECAI's one-hop module graph. Decisions
never rely on search ranking. Select by exact request, exact title, branch or
worktree. When several items exist, use the managed worktree or an explicit
selector. A missing selector in main is allowed for a single-item ledger.
Renaming leaves the original request, branch, checkout, candidate and reply
routing intact. Use `--json` after a command for automation.

## Remember a checkout

Open `erm workbench`, enter the absolute root of a repository you control
and select **Trust & open** once. Click a saved path to switch repositories.
The most recently used saved checkout reopens next time. If you set
`ERM_WORK_REPO` in the desktop environment, its path takes precedence. A new
path still needs explicit trust. A previously entered path from older
Workbench versions needs to be saved once.

From the CLI, run these commands from the root of your trusted checkout.

```text
erm work trust
erm work repos
erm work --repo /absolute/checkout status
```

`erm work trust /absolute/checkout` also works from elsewhere. CLI commands
without `--repo` keep using the current Git checkout. Merely running a CLI
command never adds a repository to your trusted list.

**Forget** or `erm work forget /absolute/checkout` removes only the saved
entry, even if the drive is offline. Worktrees, the ledger and patch files
stay intact. Use the canonical path from `erm work repos`. The registry is
private to the Linux user in `$XDG_STATE_HOME/erm/workbench/trusted.json`,
defaulting to `~/.local/state/erm/workbench/trusted.json`. It checks filesystem
identities for the saved root and Git directories, including linked
worktrees. It cannot verify the contents of the checkout. If the drive is
missing or the checkout has been replaced, inspect the location before
trusting it again. ERM will not silently open a different saved repository.

## Get the next step

Select a work item to see **Next step**, the applicable archive or log path
and a command preview. **Copy command** copies the displayed text without
executing it. You can also copy the archive or log location. Refresh after
running a command in your terminal. Refresh keeps the selected task if it
is still in the result list. Press Enter in the description field to search.

```text
erm work next
erm work hint ITEM
erm work --repo /absolute/checkout hint ITEM --json
```

The suggestions use local task state and Git checks and work offline.
They use a stable task ID in copied commands so a rename cannot change
the target. Inspect commands before running them. For an exported item,
`import --help` shows how to supply your download. For example, after
checking ownership of an older patch without routing headers, use
`erm work import /absolute/path/reply.patch --to ITEM`. For a file
already in the inbox, use `associate`. Unknown or expired routing headers
still block manual association. No next-step suggestion automatically
accepts a change, merges a branch or retries inference.

**Optional local model**. Set `ERM_WORK_MODEL` to the exact name of an installed,
local-only Ollama model you intend to use. The helper posts up to 600 characters
of a new request and module names to 127.0.0.1 port 11434. No patch or source
text is included. Confirm your local server does not forward requests. Timeout,
unavailable service or malformed replies fall back to your own words.
Suggestions affect only the title, search aliases and proposed commit subject.
Unset the variable for fully offline operation. Security items skip inference.

## Corrections and recovery

| Situation | Action |
| --- | --- |
| No headers | Inspect the downloaded file. Use `erm work inbox` then `erm work associate reply.patch --to ITEM`. Use the full digest for duplicate filenames. |
| Wrong or stale headers | Keep the reply in the inbox. Request a corrected patch. `erm work dismiss DIGEST --reason 'older reply'` records the decision and keeps the bytes. |
| Bad patch | `erm work history` shows diagnostics and private log paths. `erm work repair` exports a fresh archive with replacement instructions. Review and share only relevant diagnostics separately. |
| Main conflict | `erm work repair ITEM --onto-main` creates a linked successor on current main, supersedes the old item after export and retains its branch. |
| Manual changes | Commit the intended changes in the managed branch. `erm work checkpoint` adopts a linear series of in-scope commits, invalidates earlier replies and preserves the old base. Then export again. |
| Interrupted operation | Inspect `erm work doctor`, then `erm work recover ITEM`. It checks observed Git state, reconstructs a clean removed checkout or restores a pending learning record. Interrupted verification needs a new run. |
| Missing mounted drive or stale registration | Restore the mount and inspect `git worktree list --porcelain`. ERM refuses to prune missing registered paths. |
| Abandoned work | `erm work abandon ITEM --reason 'no longer planned'` preserves the branch, worktree and evidence. |
| Finished work | From main, `erm work retire ITEM` removes a completed worktree only when clean, including ignored files. Branch and ledger remain. |

Doctor is an on-demand scan, also used by status. It returns 1 for findings.
It checks managed branches, linked worktrees, incomplete transitions, dirty
files, missing exports and integration evidence. It does not inventory every
download on disk, back up uncommitted edits, undo arbitrary Git changes or
discover work in unrelated clones. Import only regular local patches up to
16 MiB. Inspect downloaded patches before you accept changes.

The private Erlang ledger, incoming patch bytes, exports and logs live under
the Git common directory in `erm-work/`. Managed checkouts live under
`$XDG_STATE_HOME/erm/worktrees` or `~/.local/state/erm/worktrees`. Git refs
keep committed bases, candidates and proposed integrations reachable. Back up
the repository including its common directory and worktrees while
idle. Cloning from a remote alone will not reproduce this local history.

## Security and learning

Follow [the ECAI bridge guide](erm_work_ecai.md) to publish a private snapshot
and explicitly request a main-only learning pass. Use `erm work security` to
inspect the existing monitor, repair and integration queues. Use
`erm work claim MODULE` for a unique open finding from a current snapshot.
Ambiguous results require the fingerprint. For a manually supplied advisory
use `erm work new 'Upgrade the affected dependency' --app damage --security ADVISORY`.
The local queue records remediation work independently of the upstream
monitor. Claiming does not cancel an existing ECAI repair.

`erm work learned ITEM` checks a fresh matching main snapshot for an idle,
ready, fully completed learner with no pending or failed jobs. For a separately
verified result, `--receipt REFERENCE` records your own attestation. It does
not authenticate the evidence. Security work then waits for
`erm work deployed ITEM --receipt REFERENCE` after you verify deployment.
No inference is retried automatically. No deployment or upstream advisory
closure is performed. A stale or missing feed cannot prove completion.

## Build isolation and tests

From your trusted main checkout, run `erm work deps --fetch` once and
again whenever the committed root Rebar config or lockfile changes.
Only this explicit fetch gives a dependency build network access. It runs
Rebar and its plugins in a separate Bubblewrap environment seeded with
the two committed files. It has no candidate checkout, home or live cache.
Use `erm work deps` without the flag to stage existing sources from a
trusted main checkout's `_build` instead. Both modes check test and plugin
resolution offline before publishing a private snapshot. A failed refresh
preserves the previous selection.

`erm work verify` and `erm work merge` automatically select the matching
snapshot shared by linked worktrees and check the source digest. An explicit
`ERM_WORK_DEPS` takes precedence. It must point to a trusted, absolute,
secrets-free source tree without Git metadata, links or special files.

Compile and EUnit require Linux user and network namespaces, Bubblewrap,
`prlimit`, compatible host OTP, Rebar3 and the project's native build
dependencies. A systemd user manager provides a separate 2,048-task scope.
The worker checks cgroup membership and the kernel task limit. On headless
hosts without a user manager the original per-user process cap applies.
The sandbox runs the exact commit offline with a disposable detached HEAD,
a private build filesystem and `ERM_NATIVE_VOICE=0`. The optional native
voice SDK targets need separate testing. Project-specific build hooks and
native libraries still apply. A failed sandbox or build blocks integration.

To run the focused tests from a trusted checkout, use the OTP commands below.

```text
escript apps/erm/test/run_workbench_tests.escript
escript apps/erm/test/workbench_ui/run.escript
```
