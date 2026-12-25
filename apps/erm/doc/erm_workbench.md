# ERM Workbench

Keep each ChatGPT conversation on a separate branch. Describe the task once.
ERM records the original request, creates a branch from the current **committed
local main**, and exports a manifest with a unique reply token. Workbench
never pushes a branch, rebases it or deletes stale work automatically.

## Window layout

Workbench opens in **Workflow**. Filter the queue by status or search by
title, scope, item ID or candidate hash. Choose a row or use the arrow keys
to inspect its stages and latest evidence. From 1000 logical pixels, the
queue sits beside the details and uses about a third of the window. Below
960 pixels the panels stack. The filter keeps the current result set of up
to 100 items.

Choose **Cards & setup** to open a checkout, create work, change worker
settings or return to a review. **Open item** takes you directly to the
selected item in that view. Choose **Workflow** to return to the overview.

In **Cards & setup**, the queue and the selected item sit side
by side from 1360 logical pixels at the default text size. Settings share a
row above them. Choose **Details** to switch the actions, paths and next
step to that item. Opening a diff, log or history replaces the inbox.
**Close** brings the inbox back.

The sections stack at 1300 pixels or less. Between those widths, the
window keeps its current layout. Increasing the ERM text size raises
both thresholds. Once a checkout has work items, setup collapses in
stacked or short windows. **Show setup** and **Hide setup** override this
for the current window. Drafts and open reviews survive resizing, even
with updates paused. Abort and confirmation stay outside the scroll area.

## Ask ECAI for Workbench help

Select **ECAI support** in the Workbench header. The separate window shows
a local next step for the selected item and stays available during verification,
conflict review and merge confirmation. Select the button again to bring your
draft back to the front. Closing Workbench closes its support window.

- Choose a suggested question or type your own. **Add status** copies the
  displayed stage, next step and learner summary into the draft. Review and
  edit before pressing **Send** or Enter. Shift+Enter inserts a line break.
  Changing the selection updates the local card and leaves the draft alone.
- **Direct** is the default. ECAI uses this conversation without index lookup.
  Choose **Indexed** to consult permitted knowledge indexes and related account
  history. Use **New chat** to start a separate conversation. ECAI saves sent
  messages in the account under **Workbench support**. Compute charges may apply.
- **Stop waiting** ends the local wait. The server may still finish. Use
  **Check reply** to check saved history before considering a new send.
  Support cannot run commands, approve changes, send requests to Codex,
  start the learner or record learning receipts.

The local card works without signing in. Opening it makes no ECAI request.
It reads the same [private snapshot](erm_work_ecai.md) as Workbench. A fresh
snapshot for the selected main commit can show counts for that generation.
After merging, **Check learning** is suggested only when the completed cycle
also matches the item's integration commit. Choose **Refresh** in Workbench
after a new snapshot is published, especially if updates are paused.
No work item title, source, path, commit ID, log or Codex transcript is
automatically attached. Keep secrets out of your own messages.

### Configure the guide

An open primary [ECAI Chat](erm_chat.md) window supplies its current connection
when support starts. Otherwise support uses the usual ECAI Chat settings,
including `ECAI_API_URL` and `ECAI_API_TOKEN`. Use **Sign in** for a native
login. As with other chat windows, disconnecting affects that window only.

The guide uses the default ECAI personality with fixed Workbench instructions
appended to each question. These instructions are visible in saved account
history. For an existing owned personality or dedicated knowledge indexes,
set the optional ERM application settings below before opening support.
Use the actual reference from the account and index IDs available on the
server. ECAI checks access. Set `workbench_support_indexes` to `none` for
Direct only. Omitting it inherits the chat client's index selection.

```erlang
application:set_env(erm, workbench_support_personality, OwnedRef).
application:set_env(erm, workbench_support_indexes, [WorkbenchIndexId]).
```

Rebuild and restart the desktop with the updated ERM application. The existing
ECAI conversation service must support Direct chat. Run these checks from the
repository root with OTP 27 or newer. They use a test transport and local Git.

```sh
bash apps/erm/test/chat_isolated/run.sh
escript apps/erm/test/workbench_ui/run.escript support
```

## First use

Use a trusted local Linux checkout, Git 2.38+ with a configured identity and
Erlang/OTP 27 or later. Rebuild and reinstall the [userspace release](erm_cli.md)
after updating the source. The installed `erm` launcher uses the host
`escript` to start the release's bundled ERTS. Its CLI and the GTK window
share the same Erlang command and ledger modules. Manual commands such as
`erm work status` and `erm work review ITEM` work offline. Automatic
verification requires the [running ERM desktop node](erm_work_node.md).

### Use the CLI before rebuilding the desktop

If `erm work --help` omits `session`, the terminal may still be using an old
release. Close the earlier Workbench first and read the migration notes below.
From the trusted patched source checkout, run these commands individually.

```text
escript apps/erm/packaging/userspace/install-work.escript install --link
~/.local/lib/erm-work/bin/erm work --version
~/.local/lib/erm-work/bin/erm work status
~/.local/lib/erm-work/bin/erm work deps --fetch
```

The installer compiles a native CLI archive with the host OTP compiler.
It leaves the running node unchanged. Install the matching desktop release
and restart the user service to enable the supervised worker. The optional `--link`
creates `~/.local/bin/erm` only if unused. Non-Workbench commands use the
installed desktop at `/opt/erm-user`. Use the explicit path until
`erm work --version` displays the new CLI. The installer leaves PATH and
shell settings alone. Repeat installation after updating the sources.

Once the installed desktop includes the v4 worker, remove the optional link with
`escript apps/erm/packaging/userspace/install-work.escript unlink`. This
keeps the archive, ledger, managed branches and worktrees. To build a
portable installer containing these same sources, use the `bundle` action
with a new output filename.

### Migrate existing tasks

Close older Workbench windows. If upgrading from v3, use the old CLI in
each repository to run `erm work worker stop`. Wait for `erm work worker status`
to show `stopped` before replacing the executables. Back up the Git common
directory and worktrees while idle. Build and install the updated desktop
from the full repository, then run `systemctl --user restart erm-user.service`
as the desktop user. Check `erm work --version` for `ERM node worker v4`
and `erm work worker status --json` for a running worker with
`"host":"erm_sup"`.

When migrating from SQLite, the first repository command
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

## Send work directly to Codex

For a native coding conversation, use **Open in ERM Chat** on an exported
item. The [Codex setup guide](erm_codex.md) covers login, the private
workspace, streaming, explicit revisions and session recovery. The following
archive workflow remains available for ChatGPT browser conversations.

## Run parallel ChatGPT sessions

Use **Trust & open** on a checkout you control. Enter the first request and
scope, click **New ChatGPT session**, then **Copy archive path** and **Copy
ChatGPT prompt**. Attach that archive and paste the prompt into a new
conversation. Repeat for each task. ERM watches Downloads for trusted
checkouts even with Workbench closed. Pausing the window suspends display
updates and cancels pending automatic repair requests. Use
`erm work worker stop` to suspend automatic intake and verification for
the repository.

The same workflow is available from a terminal at the checkout root.

```sh
erm work trust
erm work session "Add the wallet tab" --app damage
erm work session "Add the billing tab" --app damage
erm work watch
```

Each session creates a separate worktree, branch and archive. Read the archive
before sharing. It contains a scoped copy of committed local main, your request,
`REQUEST.md` and `ERM-WORKITEM.json`. Uncommitted edits stay in the original
checkout. Two requests with identical titles and commit IDs still have distinct
128-bit export tokens. ERM does not open browser tabs or upload files. Attach
one archive per chat and ask it to follow the enclosed instructions.

Download each response as a plain `.patch` or `.diff`. The requested filename
is `erm-<32 lowercase hex digits>.patch`. The two routing headers are
`X-ERM-Export` and `X-ERM-Base`. If the browser renames the file, intact
headers can still route it. Without headers, only the exact token filename
or a browser-numbered copy can match. A new export expires the previous
token. Tokens identify a request but cannot authenticate the sender.

### Persistent verification

The desktop node starts `erm_work_sup` under `erm_sup`. It discovers available
trusted checkouts at startup and checks the registry about once a second.
Trusted linked worktrees share one worker per Git common directory. The
worker stays out of root, greeter and session-host processes.

Run `erm work watch` at the trusted checkout root to see the current attempt
and follow new events. Press **Ctrl+C** or close the terminal to detach.
The worker continues scanning Downloads and verifying queued candidates.
Multiple terminals can follow the same queue. Both forms of `watch` are
read-only and report an error if the worker is offline.

| Command | Effect |
| --- | --- |
| `erm work worker status --json` | Show the worker state and durable queue. A live worker also reports the ERM PID, profile and latest results. |
| `erm work watch` | Print a snapshot and follow events until detached. |
| `erm work watch --once` | Print a single live snapshot and exit. |
| `erm work abort ITEM` | Cancel one queued or running automatic check and return the candidate to review. Other items continue. |
| `erm work worker stop` | Disable automatic intake, finish the active job and leave unclaimed jobs queued. The setting survives node restarts. |
| `erm work worker start` | Re-enable a stopped repository with the node default profile. If ERM is offline, the setting is saved and the command reports a timeout. |

The ERM application setting `{work_verification, #{enabled => true, profile => eunit}}`
gives the defaults. To switch a repository's profile, run `erm work worker stop`,
wait until `erm work worker status` shows `stopped`, then run
`erm work worker start --profile eunit`, substituting `compile` or `check`
if needed. The choice survives a node restart. The `check` profile only
checks structure.
On either form of `watch`, `--profile` checks the active profile and rejects
a mismatch without changing it.

The worker uses a private lock and an atomically updated status file beside
the ledger. The first line of `watch` matches the `--once` snapshot and includes
`observer`, `watching`, `verification` and `last_results`. Subsequent lines
report new events. A slow observer can catch up on the last 16 events.
Use `erm work history ITEM`
for the full record. OTP supervises the scanner and verification jobs
separately. When the desktop service restarts, ERM resumes enabled queues
and retries interrupted jobs on their original candidates after acquiring the
verification lock. Inspect an item already in `review` before using
`erm work retry ITEM`. Forgetting a checkout revokes access through that path.

The worker polls the XDG Downloads folder or `~/Downloads`.
It waits 350 ms between scans by default. Set `ERM_WORK_POLL_MS`
to 200–5000 to change it. The CLI prints `poll_ms` at startup. Set
`ERM_WORK_DOWNLOADS` to an absolute local directory without symlinks to
override the location. Set these variables and any `ERM_WORK_DEPS` override
in the ERM service environment and restart the service while idle. Changing
the observer's shell environment leaves the running worker unchanged.

ERM needs two matching reads. A busy directory, safety checks and preparing
the candidate add time before the queue entry appears. A full scan batch
keeps new arrivals for the next available slot ahead of the old backlog.
At startup ERM checks recent files first in a large folder. File times
only influence scan order. ERM waits for browser partial files to finish,
ignores unrelated downloads and deduplicates by SHA-256.
It checks the export, scope and patch in a private Git index. Competing replies
in a scan, conflicting identifiers, stale tokens and invalid edits stay in the
inbox. A later reply cannot silently replace a bound candidate.

The observer prints queue transitions, matched or held downloads
and completed checks. An `auto_verifying` entry includes `auto_job`, the
identifier for this attempt, and `auto_log`, the path to its private log.
Retries of a busy verifier lock leave the displayed queue unchanged.
Recovery after a worker crash creates a new attempt and a new log.

Run `erm work hint ITEM` from another terminal to find the active log.
Use `tail -f -- PATH` with that path for build progress. Build output is
written as it arrives, up to 1 MiB per command. A build step can buffer its
own output. Use the recorded result to confirm success.

The observer reports completed checks in `results` with the
item ID, state, profile, log paths and any error. Look for `verified`
after a successful build or test, `checked` after a structural check,
`review` after a failure or `verification_queued` when main advanced.
An empty queue alone says nothing about success. For a check that
finished before startup, inspect the item with `erm work hint ITEM --json`.
If a download seems missing, run `erm work scan` in another terminal
and inspect `erm work inbox` before downloading another copy.

| Command | Result |
| --- | --- |
| `erm work scan` | Match downloads once and queue valid replies. An enabled worker can pick them up immediately. |
| `erm work status --json` | Inspect item IDs, states, verification queue and preview commits. |
| `erm work inbox` | Inspect unassigned replies. Untagged ordinary downloads require manual import. |
| `erm work review ITEM` | Inspect the original diff against the session snapshot. |
| `erm work review ITEM --preview` | Inspect the combined diff against its pinned main. A stale preview is refused. |
| `erm work history ITEM` | Locate failures and verification logs. |
| `erm work retry ITEM` | Queue the same candidate again after fixing a build issue or after main advances. |
| `erm work retry-eligible --json` | Requeue all eligible stale, unaccepted candidates and list blocked items. |

Replace ITEM with the full work item ID. Automatic checks run one at a time
per repository, with intake still available during builds. Prepare the offline
dependencies before using the default EUnit profile. When the sandbox is
unavailable, the item stays in review. A queued job survives a restart. A
running job interrupted by a crash is checked again when the ERM worker resumes.

When main has moved, ERM checks the original candidate and a private merged
preview. Git resolves whole-file choices. For concurrent edits to the same
regular `.erl` file up to 4 MiB, a separate Erlang VM runs the ECAI semantic
engine. Independent clauses such as wallet and billing can combine. An
overlapping wallet clause, unsupported conflict or failed check needs review.
When a supervised worker starts or observes a new main or ledger event, it
requeues failed and previously checked/verified unaccepted candidates whose
recorded verification baseline is a strict ancestor of current main. A
candidate-first failure before its preview is built counts against the
original base, not the untested preview target.
Each queued retry pins the new target, clears obsolete approval evidence,
retains the previous attempt in history, and uses **merge-first** regardless
of the initial intake strategy: conflicts are resolved or reported before
tests, and the combined candidate is tested using the worker's active
profile (application-scoped for EUnit). A successful result on an obsolete
main cannot be accepted, even with the worker stopped. The existing full
umbrella EUnit integration gate still applies.

The **Retry eligible** button and `erm work retry-eligible --json` perform
the same durable queue reconciliation on demand, including while the worker
is stopped; use `erm work worker start` to process the queue. The command is
safe to repeat: same-baseline failures do not loop. Aborted, accepted,
already merged, superseded and unattempted items are not restarted.
Dirty/missing worktrees, explicit Codex follow-ups, missing commits and
non-fast-forward main changes are skipped for manual review. No branch is
rebased, no checkout is reset, and no automatic accept, merge or push occurs.
If main advances during a successful run, ERM queues another merge-first
pass; a failure on an older baseline becomes eligible at the next service
poll. Use `erm work repair ITEM --onto-main` for a replacement snapshot.

Automatic verification leaves main and managed worktrees untouched. Review
each result, then use the explicit acceptance and integration commands below.
The final merge builds and tests the combined commit again.

## Manual handoff and explicit integration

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
For manual intake, save the reply as a plain Git patch outside the watched
Downloads directory. Replace ITEM with the task ID from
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

### Choose EUnit coverage

Automatic verification, **Retry checks** and **Verify EUnit** run EUnit for
the application in the work item's stored scope. For example, an `apps/ecai`
candidate and its private merge preview run ECAI's inline, companion and
standalone test modules. Rebar may still compile other apps and run their
build hooks. Any compilation error, failing test, empty selection or missing
test summary blocks the application check.

The first line of the private log and the `eunit_scope` field in JSON identify
the selected application or `umbrella`. A passing application check allows
review and acceptance on the work branch. The default EUnit merge rebuilds
and tests the same stored application on the exact **combined** commit, using
validated dependency cache but never candidate project BEAMs or test results.
Integration uses fail-fast EUnit; `--profile compile` remains an explicit
compile-only merge option. The full umbrella is reserved for **Release**.
The legacy `verify --full` command now directs operators to Release.

### Release main

Release is a repository action, independent of the selected work item.
Press **Release**, inspect the pinned main commit, then **Confirm release**.
The monitored background worker runs clean offline umbrella EUnit with
collect-all failure handling and a positive passing-test summary. No
project or dependency build cache is reused. Cancel at a safe point with
**Abort operation**. Automatic verifiers must finish before the release
can acquire their exclusive verifier gate.

When regression passes, ERM rechecks the exact clean main checkout, records
a private receipt and creates a non-overwriting lightweight Git tag
`erm-verified-<full-main-oid>`. It never pushes, deploys, packages, or
publishes an NFT. Failure, cancellation, stale main, or an unavailable
sandbox creates no new release tag. Previously verified tags remain intact.
A new main commit is shown as not released until its own regression passes.
The private receipt includes the commit, scope, clean policy, attempt ID and
local log; a manually created tag alone is not evidence.

CLI equivalent from a clean main checkout:

```sh
erm work release "$(git rev-parse refs/heads/main)"
erm work release-status --json
```

Keep external Git operations out of the checkout during release. ERM
serialises its own writers and uses a Git ref transaction that verifies main
and atomically creates the tag. A crash
between the passing receipt and tag leaves an untagged/pending release,
while a matching passing receipt and tag are recoverable as verified.

### Run selected EUnit modules

For a candidate in `review`, `checked` or `verified`, run a scoped diagnostic
from the trusted checkout or the managed worktree. Replace ITEM with the ID.

```sh
erm work verify ITEM --module damage_balance_cache_tests
erm work verify ITEM --profile eunit \
  --module=damage_accounts_balance_tests,damage_balance_cache_tests,damage_node_wallet_balance_tests \
  --json
erm work history ITEM
```

Use one comma-separated list of 1 to 64 distinct module names without spaces,
paths or file extensions. The default profile is EUnit. Other profiles,
automatic retries and merges reject `--module`. The verifier uses the stored
candidate commit, the same offline dependency cache, verifier lock, resource
limits and Bubblewrap sandbox. Rebar can still compile all umbrella apps.

Each run has a private log and separate `scoped_verification_started` and
`scoped_verification_finished` history events. The `scoped_verification` object
in JSON identifies the commit, modules, profile, result and log. A successful
run requires a zero exit and a positive EUnit summary for the selection as a
whole. A missing summary, unavailable sandbox, failed test or replaced candidate
returns a nonzero exit. An interrupted diagnostic leaves no passing evidence.

Module diagnostics preserve the item state, prior verification and the
merged preview. A module pass cannot authorise acceptance or integration.
Run the ordinary verification sequence when ready.

### Verify and integrate the candidate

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
invocation reports busy. External Git clients do not share this lock. Only the verification queue drains automatically.
Integration requires an explicit merge. Each successful integration creates one local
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

Open `erm workbench` and choose **Cards & setup**. If settings are hidden,
select **Show setup**. Enter the absolute root of a repository you control
and choose **Trust & open** once. Click a saved path to switch repositories.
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

## Workflow overview

The stage strip summarises Worktree, Patch, Checks, Accept and Local main.
A question mark indicates missing evidence. Waiting includes outstanding
patches and queued checks. Ready includes actions at several stages.
Merged requires evidence from local main and says nothing about release.
A follow-up displays its recorded parent ID. Retries share the same history.

After selection settles, a local read shows recent activity or a redacted
failure excerpt. For recognised EUnit output, the comparison and test totals
appear above the log. Review excerpts before sharing any text. Opening the
overview never marks a diff reviewed or sends a report.

### Automatic fixes in the original Codex thread

**Auto-fix on** is the default in the desktop Workbench. A newly recorded
candidate or merged-preview verification failure can start a **10-second**
countdown. Check the title and short ID above the queue. Hover over this
notice to inspect the outgoing text. **Cancel send** cancels that failure.
The status bar stays above both views, even while scrolling. Each failure
gets a separate countdown, including failures outside the current filter.

Use **Auto-fix on** to switch it off for this window. Set
`ERM_WORK_CODEX_AUTOFIX=0` before launching Workbench to start with it off.
Switching checkouts, pausing updates or closing Workbench disarms pending
countdowns. Opening the app or turning the feature back on does not replay
old failures. Once sent, the request cannot be withdrawn. Open the original
chat to stop a running turn.

ERM resumes the saved thread and checks its original account, export,
candidate, workspace and main. It sends a constrained repair request with
a recognised check category, test counts and available module or line
information. Full logs and composer text stay local. Codex retains its
normal access to the scoped snapshot. A fresh, matching ECAI graph can
suggest up to three in-scope modules from the snapshot. A missing or stale
graph contributes no hints. The retry does not train ECAI on failed code.

Each export permits one automatic correction attempt. ERM records the
attempt before contacting Codex. A changed patch enters scoped verification
again. If verification fails again, inspect the item and continue manually.
A missing original thread, a changed or busy session, an edited workspace,
a security finding, an unrecognised diagnostic or a stopped verifier needs
manual attention. Downloaded patches, conflicts and failed final merges
keep their existing explicit handoff. Auto-fix does not approve changes,
merge, release or deploy them.

### Retry the same candidate

**Retry in 10s** schedules one verification retry for an eligible failed
review without asking Codex to edit it. This separate timer starts on
request. To cancel it, choose **Cancel retry**, switch items, change filters
or leave Workflow. Paused updates disable the shortcut. A change to the selected item or main invalidates the request.
At expiry the usual locked retry path checks the current ledger, candidate
and repository again. A retry can replace the previous preview and check
results. It preserves attempt history. No retry intent survives a restart.
Acceptance, conflict decisions, merge, release and sending an edited draft
still require user action.

## From prompt to local merge in the desktop

Open the trusted checkout that has `main` checked out. In **Cards & setup**,
each row shows the title and status. Choose **Details** to select a work
item. Its actions, next step, paths, command and any blocker appear together.
Hover over an action for more detail.
**Accept** appears only after you review the current candidate.

The first click takes effect immediately. Workbench ignores repeated clicks
on the same action for the same item for 350 ms. When a confirmation appears,
check the item title and choose whether to proceed or cancel.

Use **Provider** and **Model** in the main window to choose defaults for new
Codex chats. You can adjust them above the chat composer before sending.
See [provider configuration and saved threads](erm_codex.md#provider-and-model).

1. Enter the prompt and scope, then choose **New ChatGPT session**.
   For an existing worktree, select it and choose **Create snapshot**.
2. Choose **Open in ERM Chat**, review the prompt and send it. Alternatively,
   use **Copy ChatGPT prompt** and **Copy archive path** to share the snapshot
   yourself. Save the named patch in Downloads. The ERM worker matches it to
   the export and queues checks. If inactive, choose **Start worker** to enable
   verification for this repository. For a manually imported reply marked
   **Patch received**, choose **Prepare patch**.
3. Choose **Review diff** to inspect the stored candidate. If available,
   **Merged preview** shows the combined changes against the recorded main.
   Large diffs have page controls. **Verify EUnit** tests the item's application.
   **Retry checks** queues the worker again, including a fresh preview
   when main has moved. A structural check alone leaves **Accept** hidden.
4. After compile or EUnit succeeds, open **Review diff** for the current
   candidate. Choose **Accept** to advance only its work branch. Choose
   **Queue for merge** to make it available for manual integration.
5. Choose **Merge into main**. Check the task, candidate ID and main ID,
   then choose **Confirm merge**. ERM tests the affected application on the
   combined commit, checks both clean checkouts again and fast-forwards local
   main. Nothing is pushed. **Cancel** dismisses the confirmation without
   changing branches.
6. When ready, choose **Release** and confirm the exact main commit to run
   clean full regression and record the local verified tag and receipt.

### Resolve conflicts on the same work item

If main has advanced and a preview or merge stops on overlapping edits,
close the item's Codex window and choose **Resolve conflicts**. A conflict
can stop preview construction before EUnit has started. This action uses
the committed inputs directly, even if the old log is unavailable. It works
before acceptance and on an already queued merge.

A clean plan resumes scoped EUnit automatically. New EUnit jobs check the
combined preview during the existing attempt. For an item already marked
**Merge blocked**, choose **Resolve conflicts** once to recheck current main.
When only some files need a decision, the editor lists just those files.
ERM checks the other files against the exact proposals again on submission.

A successful three-way text merge can supply a preview for a non-Erlang
file or an Erlang declaration change reported as `attribute_context_changed`.
Overlapping function edits reported by ECAI, unresolved markers, deletions
that require a choice and saved manual resolutions still need attention.
Editing a draft or refreshing the window never starts a verification job.
Check **Review diff** and **Merged preview** before advancing a combined
resolution. Acceptance and merge remain explicit.

If main edited a file that the candidate deleted, open **Show diff** to
compare the base with main. **Keep main file** asks you to confirm the
path and both commits. Cancel leaves the decision open. The preview uses
the exact file and mode from main and keeps the other proposed changes.
The candidate itself still shows the deletion in **Review diff**.

* **Keep and verify** starts scoped EUnit on the combined preview.
* **Keep and continue** moves to another unresolved file. Review it
  separately. Marking the last text file reviewed prompts for verification.
  Use **Undo keep main** to withdraw a file decision before submitting.
* After EUnit passes, check **Review diff** and **Merged preview**. Accept,
  queue and merge remain separate steps. The same item, candidate and
  Codex thread are used throughout.

1. Start with the summary. While a file has unresolved chunks it describes
   the candidate relative to the base. When the draft is complete it describes
   what main would gain. Names of buttons, declarations, functions and document
   sections are local hints. Where names are unavailable the summary gives a
   line range or a byte offset. A change to Erlang declarations can trigger
   `attribute_context_changed` even when the text already combines cleanly.
   For a clean proposal, review the combined result after EUnit runs.
2. Each row summarizes both sides of one change. Use its numbered button
   to jump there, or **Skip to next** to leave it open. The last chunk
   wraps to the first. The number after # identifies the same occurrence
   even when earlier chunks disappear. **Flag for review** checks the
   selected chunk locally and keeps it out of automatic staging. Write an
   optional single-line note (up to 1024 UTF-8 bytes). Mention identifiers
   such as `wb_copy` for a literal lookup in small chunks. Workbench checks
   up to three such names and gives the first matching line on each side.
   Use **Next flagged** to cycle through flags in this file. **Clear flag**
   keeps the note and releases the hold. No inference runs or messages are
   sent. Notes and flags live only in the open editor. Closing discards them.
3. Use **Show diff** for the two sides and **See suggestion** for the combined
   edit when available. Green + marks additions and red − marks removals.
   Old and new lines use file numbers when both locations are unique.
   Otherwise the caption says **Chunk lines**. Colors can fall back to plain
   text. **Whole file** shows main against the draft with file line numbers.
   **Hide diff** returns to the summary.

   - **Approve & next** applies the suggested combination to the draft.
     **Review choices** opens the two sides when no suggestion is available.
     **Approve main** or **Approve candidate** takes that side only. These
     choices require the complete selected comparison and advance one chunk.
   - **Auto-resolve chunk** and **Auto-resolve file** stage eligible edits
     in the draft. Staged and approved counts are separate. Both still
     require review of the complete file. **Undo** restores the previous
     choice and notes until you edit the draft or switch files.
   - To combine parts yourself, choose **Edit resolution** and compare
     **Base**, **Main** and **Candidate**. **Find marker** jumps to the first
     open block. **Back to summary** refreshes the description. Manual edits
     invalidate the chunk decisions. If marker blocks changed, check and
     acknowledge any notes from the earlier draft before reviewing the file.
4. Choose **Mark reviewed** for each complete file. **Next unreviewed**
   skips finished files. **Edit again** unlocks a reviewed file. The bordered
   confirmation bar asks before discarding unsaved work or verifying.
5. Once every file is reviewed, choose **Verify resolution** and confirm.
   ERM rebuilds the merge in a private Git index and runs scoped EUnit on the
   combined commit, regardless of the normal candidate-first setting.
   No working checkout advances. If checks fail, correct the result and
   verify again. Submitted edits can be reopened against the same inputs.
6. Inspect **Review diff** and **Merged preview**. The first shows the
   original candidate. The second shows exactly what main would gain.
   Choose **Accept**, then **Queue for merge** if the item was in review.
   For queued work, go directly to **Merge into main** and confirm.
   ERM retests the same two-parent commit before it advances local main.

The item ID, work branch, candidate, export token and Codex journal stay
bound to the original item. **Codex history** displays saved messages after
acceptance or merge without starting another turn. Conflict review uses
Erlang/OTP and Git directly. It needs no shell scripts, Python or jq.

Automatic suggestions use the intact three-way blocks from Git. They can
keep identical edits, take the changed side when the other matches the base,
combine separate line changes and combine simple additive Erlang exports.
In Erlang files the editor can keep separate literal field resets in a map
and move simple new GTK button handlers when the candidate moves an unchanged
handler to `click/2`. It retains the guards and action bodies. The ready count
applies to this file. At zero, use **Show diff** to compare the two edits
or **Edit resolution** to combine them. Auto-resolve never picks a winner
for competing edits. The draft comparison limits output to 256 KiB and flags large
or incomplete views. Open the editor to inspect full text. Candidate and
merged Git diffs also show old and new line numbers where the patch format
permits it. These display changes never alter the submitted bytes.

An edited selection, changed chat during review, busy session or moved
main prevents stale submission. Refresh and reopen the editor. **Discard
resolution** clears the saved selection and its verification result while
keeping the original candidate, chat and audit events. Ordinary verification
can then run again. No resolution is automatically carried to a new main.

Manual review supports regular UTF-8 files with matching Git modes.
Keeping a file requires a change on main, a deletion in the candidate
and other changes to verify. ERM rejects detected renames, deletions on
main, file and directory collisions, mode conflicts, sensitive paths,
binary data and extra edits. The limit is 4 MiB per file and
32 MiB for the combined review. Unsupported changes require separate repair.

### Background merge checks

Combined-commit checks run in a monitored background process, never on the
GTK Workbench process. The progress strip identifies the work item, actual
phase, tested commit (once prepared), and elapsed time, independently of
**Pause updates**. The already-loaded work list remains selectable; paths can
be copied and the next request drafted. **Refresh** and **Find** are deferred
until the merge releases its repository lock. The current repository and
mutating actions remain locked to avoid conflicting writes and stale approval.
Choose **Cancel merge checks** to stop waiting or abort the sandbox safely.
After the last clean-check and cancellation checkpoint, publishing the tested
commit and recording its receipt cannot be cancelled; the UI reports the
actual result. An unexpected worker exit requires refreshing/recovering the
ledger before attempting another merge.

The desktop uses the saved repository and stable item ID. If the candidate,
item or main changes, review the refreshed selection before trying again.
Actions refresh the selected item even when automatic display updates are
paused. Closing a window does not cancel a running Git transaction.

### Send a failure back to Codex

For a manual report, cancel any pending automatic send for the item.
Select the failed item and choose **Draft report** in Workflow or
**Report to Codex** in Cards & setup. **View log** is optional.
The report uses the recorded attempt, independent of which page is visible.
ERM removes terminal formatting and selects failure excerpts
from the last 256 KiB. The draft is capped at 10 KiB. Check for private
data, credentials and misleading log text. Redaction can miss secrets.

- For a Codex candidate, the report opens in its existing conversation.
  **Resume Codex chat** also reopens that conversation without a report.
- For a downloaded patch, **Start Codex chat** opens a new conversation
  with the same candidate. Browser history stays in the browser. ERM keeps
  the previous patch and verification evidence locally. Patches addressed
  to the old snapshot can no longer update the item.
- After a failed merge check, **Start follow-up** supersedes the queued item
  and opens a new chat with the original proposal and its base. The accepted
  branch remains intact. The follow-up needs verification and review again.

Edit the draft and choose **Send report to Codex**. **Discard report** restores
the previous composer text. Discarding the draft leaves a confirmed snapshot
or follow-up in place. If you retry or change the candidate, prepare a fresh
report. Changed code returns to the verification queue. Review the new diff
before accepting it.

### Repair from a fresh snapshot

**Repair** keeps the work item, original request, scope and base commit.
ERM saves the old patch and any recorded chat separately. The new snapshot
starts from the base files, and opening it in ERM Chat starts a separate
conversation. Only patches for the new snapshot can update the item.

To keep working on a Codex candidate in its conversation, choose **Resume
Codex chat** or **Report to Codex** before creating a fresh snapshot. If you
use **Repair** after a patch failed to apply, include the relevant error from
**History** and any decisions the new chat needs.

### Stop work

| Control | Effect |
| --- | --- |
| **Cancel** | Dismiss an unconfirmed action. |
| **Abort operation** / **Cancel merge checks** | Stop the active operation at the next safe point. A stopped EUnit run returns to review. A stopped merge check leaves the accepted item queued for another merge attempt. Once publishing begins, wait for the actual Git/ledger result. |
| **Abort checks** | Cancel the selected queued or running automatic verification. An old result cannot approve a retry. |
| **Stop** in ERM Chat | Interrupt report preparation or a Codex turn. Text already sent cannot be recalled. |
| **Stop worker** | Disable new automatic intake and checks for this repository until **Start worker**. Use **Abort checks** to interrupt an active job. |
| **Pause updates** | Pause the window's automatic refresh. Verification continues. |

Cancellation preserves completed steps. Once a Git fast-forward starts, ERM
finishes the update and records its outcome. Refresh and check **History**
if the action completed while you pressed Abort.

### Work item status

| Status | Next step |
| --- | --- |
| Verification failed | Choose **View log**. Fix missing build inputs and retry, or select **Report to Codex** to revise the candidate. Choose **Repair** to start from the base files again. |
| Verification aborted | Choose **Verify EUnit** or **Retry checks** for a candidate. For a queued merge, choose **Merge into main** and confirm again. |
| Merge blocked | Preserve local edits, finish any Git operation or open the trusted main checkout, then refresh. Use **Resolve conflicts** to stay on the current item and keep its chat. **Follow-up** starts a separate item on current main. |
| Merge verification failed | Inspect **View log**. Once the cause is fixed, retry **Merge into main** and confirm again. |
| Recovery needed | Choose **Recover** to check Git against the interrupted transaction. |
| Merged · ECAI learning pending | No further merge is needed. **Check learning** records a matching completed ECAI cycle while this commit is still the main tip. If main has moved, use the receipt workflow. |
| Merged · Deployment pending | The change is on main. Record deployment evidence separately for the security item. |
| Candidate already on main | The exact candidate is reachable from main without a matching ERM merge record. Check the history. ERM suppresses another merge and leaves the ledger intact. |
| Recorded merge missing from main or merge status unknown | Inspect the local references and objects. ERM cannot confirm the recorded integration. |

The merged label is based on Git ancestry of the recorded integration and its
candidate parent. Later commits, including reverts, preserve this historical
fact. Squashes and cherry-picks can have different commit IDs. A matching
title or similar diff alone cannot confirm that a candidate landed.
The JSON status includes `status_label`, `merge_status`, `merged_commit`,
`main_head` and `actions` alongside the original ledger `state`.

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
| Main conflict | Choose **Resolve conflicts** in Workbench to review and verify on the existing item. Use `erm work repair ITEM --onto-main` only when you want a new linked successor. |
| Manual changes | Commit the intended changes in the managed branch. `erm work checkpoint` adopts a linear series of in-scope commits, invalidates earlier replies and preserves the old base. Then export again. |
| Interrupted operation | Inspect `erm work doctor`, then `erm work recover ITEM`. It checks observed Git state, reconstructs a clean removed checkout or restores a pending learning record. The ERM worker reclaims interrupted automatic checks. Rerun an interrupted manual check. |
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

The ERM worker, `erm work verify` and `erm work merge` automatically select the matching
snapshot shared by linked worktrees and check the source digest. An explicit
`ERM_WORK_DEPS` takes precedence. It must point to a trusted, absolute,
secrets-free source tree without Git metadata, links or special files.

Each disposable checkout gets its own `ebin` directory before Rebar starts.
This lets pre-compile hooks such as the `aebytecode` opcode generator run
`erlc -o ebin/` even when the source cache excludes build outputs. The
cache stays unchanged. If an older verifier failed writing
`aeb_fate_generate_ops.bea#`, upgrade ERM as described above and run
`erm work retry ITEM` followed by `erm work watch` from the trusted checkout.
The retry reuses the stored candidate and existing dependency snapshot.

Compile and EUnit require Linux user and network namespaces, Bubblewrap,
`prlimit`, compatible host OTP, Rebar3 and the project's native build
dependencies. A systemd user manager provides a separate 2,048-task scope.
The worker checks cgroup membership and the kernel task limit. On headless
hosts without a user manager the original per-user process cap applies.
The sandbox runs the exact commit offline with a disposable detached HEAD,
a private build filesystem and `ERM_NATIVE_VOICE=0`. The optional native
voice SDK targets need separate testing. Project-specific build hooks and
native libraries still apply. A failed sandbox or build blocks integration.

### Reuse compiled dependencies in Workbench

Use `erm work --version` to check for `ECAI build cache v1`. Install the
updated desktop release and restart its user service while idle for the
automatic worker. The standalone CLI updates manual commands only.

From a trusted checkout with prepared dependencies, run the first command
for the normal EUnit worker. Run the second if you also use compile checks.

```text
erm work deps --warm
erm work deps --warm --profile compile
```

If the source snapshot is missing, use `erm work deps --fetch --warm` once
for EUnit. Every successful `deps` source refresh selects a new generation.
Warm any other profiles against that generation without another fetch.
Only the explicit fetch step has network access. Warming uses the committed
local main config and lock, the selected source snapshot and an offline
Bubblewrap build at `/build`. It runs `as test compile --deps_only` for EUnit
or `compile --deps_only` for compile. Failed compilation leaves the selected
generation's previous pack untouched.

The ECAI canonical encoder and SHA-256 identify the profile, build settings,
system tools, compiler, OTP headers, dependency bytes, Rebar inputs, project
headers and application descriptors. A project source edit can reuse
dependencies. Project BEAMs, Rebar graphs, native objects, links and test
results are excluded. The writer skips checkouts with native directories,
Makefiles, config scripts, selected build hooks or changed source trees.
Rebar still runs the requested build and tests. It may recompile inputs.
Merge uses the validated dependency cache and a fresh project snapshot.
Release always uses the source snapshot alone.

The local user owns the trust boundary. Private packs live beside `sources`
in the selected generation under `$XDG_STATE_HOME/erm/rebar-inputs`
(default `~/.local/state/erm/rebar-inputs`). The checksum detects damage.
Keep that directory private and never import packs from other users.
The verifier unpacks a validated pack into a private directory and mounts
it read-only. It hashes the sources again as it copies them inside the job,
then sets stable timestamps only on matching checkout inputs and BEAMs in
the disposable build. A source mismatch during staging stops the build.

Cache v1.1 accepts ordinary and gzip-compressed BEAMs. It checks each
compressed stream and its expanded size, then stores the original bytes.
Warm-up reports the compressed count. If a file is unsupported, the summary
shows the skipped count and first affected path. Rebar compiles missing
modules from the source snapshot. If no BEAMs qualify, the previous pack
stays in place. Reinstall the CLI after applying the fix. Already prepared
sources can be reused without another fetch.

Look for `ECAI dependency cache` in the verification log. A hit reports the
BEAM count, payload bytes and host restore time. A missing, incompatible
or invalid pack falls back to normal source compilation. A changed lock
or missing source snapshot still requires trusted dependency preparation.
An explicit `ERM_WORK_DEPS` override bypasses reuse. Set
`ERM_WORK_BUILD_CACHE=0` to disable reads in the CLI or the worker's service
environment. Restart the service after changing its environment.

### Native EUnit requirements

Umbrella EUnit runs, `apps/ecai` checks and focused `ecai_locate*` tests need the native
`elocate` executable. When the snapshot includes ECAI's
`scripts/build_locate.escript` and the executable is absent, the worker
runs that builder inside the offline sandbox before Rebar stages the
application's `priv/locate` directory. The builder's native toolchain
must be available there. Its output stays in the disposable build.

The motion and voice training suites use GTK4, Xvfb, xvfb-run, xauth,
X keyboard data and xkbcomp. Voice training also uses xdotool. The
sandbox supplies synthetic account records, loopback name resolution
and private storage for compiled keyboard maps. It does not mount the
desktop display or the host account database. Both GTK suites use Cairo
with GLX disabled on their private Xvfb displays. When available, xdpyinfo
or xdotool checks the authenticated display before the test starts.
If the probe fails, inspect the Xvfb diagnostics in the suite output.
A server crash at this stage prevents the native GTK checks from running.

After the display probe, the motion and voice runners start Erlang with
long names on `127.0.0.1`. The GTK supervisor derives the C-node host from
that address. This uses the native loopback handshake without looking up
the machine hostname. If the C-node exits before it becomes ready, check
that EPMD and Erlang distribution can communicate on IPv4 loopback inside
the sandbox. The tests require no external network access.

Workbench runs the verifier from the installed release. Changes to the
sandbox take effect after installing the updated desktop release and
restarting its worker. Retrying a candidate alone uses the same verifier.

### Tests and timing

To run the focused tests from a trusted checkout, use the OTP commands below.

```text
escript apps/erm/test/run_workbench_tests.escript
escript apps/erm/test/workbench_ui/run.escript
escript apps/erm/test/locate_isolated/stage_test.escript
```

Run the offline benchmark on a trusted host with Git, OTP and Rebar3 on
PATH. The optional last argument supplies the root of a local JSX 3.1.0
source tree. Omit it to use the two generated Erlang dependencies alone.

```text
escript apps/erm/bench/work_build_cache.escript 5
escript apps/erm/bench/work_build_cache.escript --mixed
escript apps/erm/bench/work_build_cache.escript 5 /path/to/jsx-3.1.0
```

The `--mixed` run checks 75 compressed and 75 ordinary BEAMs per profile.
The benchmark uses disposable trusted fixtures and a fixed build path,
without Bubblewrap. It measures preparation separately, alternates the order
of clean and restored runs and emits JSON in microseconds. It checks every
dependency and project BEAM digest, counts rewrites and requires an edited
candidate's failing EUnit assertion to be detected. The production worker
retains its mandatory sandbox. Compare on your actual queue before using
fixture timings to estimate savings.

On a Linux verification host, run
`escript apps/erm/bench/work_build_cache.escript --sandbox` for a separate
offline integration check. It requires the actual system tools and network
namespace isolation. It warms EUnit, verifies a clean run and a cache hit,
then requires the intentionally broken candidate to fail on a hit.
