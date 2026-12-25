# Codex in ERM Chat

An ERM work item can run a Codex coding session using your ChatGPT sign-in.
Each export has an independent thread, filtered source tree and verification
record. ERM owns the patch and queue. The native bridge speaks JSON-RPC over
the official Codex executable's standard input and output.

An existing chat on chatgpt.com stays in the browser. Use the existing archive
and Downloads workflow for those chats. ERM Chat opens Codex threads created
by this bridge. ECAI conversations and Direct mode keep their existing backend.

## Set up

Use Linux, a configured Git identity, Git 2.38+, a committed local main, OTP
27+ with development tools and a current native Codex CLI that supports the
App Server permission profile below. The Workbench installer needs no API key.
Check your login as the desktop user before sending the first message.

```sh
codex --version
codex login status
```

If needed, run `codex login` and sign in with ChatGPT. This integration
refuses API-key sessions. Model use is subject to your account's permissions
and usage limits. Opening a work item, looking at history and running the
offline tests require no inference. Sending a message shares your prompt and
relevant source context with the selected provider (OpenAI by default).
Inspect the export before sharing it.
The export filter cannot detect every secret.

If the desktop cannot find the binary, set `ERM_CODEX_BIN` to its absolute
path in the ERM service environment. This variable selects a trusted local
executable. Use an official installation. If your profile enables extra MCP
servers or an incompatible legacy sandbox mode, use a dedicated Codex home
for both login and ERM. Set these in your shell before launching ERM or
provide the same variables to the desktop service.

```sh
export CODEX_HOME="$HOME/.local/state/erm-codex-login"
mkdir -p -m 700 "$CODEX_HOME"
codex login
codex login status
```

Keep that home outside your repository and exported scratch folders. Use
the same profile when reopening a saved thread. ERM never reads or copies
the Codex credentials file.

## Provider and model

In the Workbench main window, click **Provider** and **Model** to cycle through the
choices for newly opened Codex chats. Each chat has its own controls above
the composer. Changing a choice sends nothing. Switching providers selects
that provider's first model. A button is disabled when only one choice is
available. **Codex default** leaves model selection to Codex.

The first accepted turn binds the provider to the thread. Use a new export
to switch providers. You can change the model between turns. Reopening a
thread restores the last accepted choice, including for automatic fixes.
Older threads use OpenAI with the Codex default. Browser handoff is unchanged.

By default only OpenAI is enabled. To customize the model list or enable
another trusted Codex provider, set the `codex_models` application environment
key for `erm`. For example, an Erlang system configuration can contain

```erlang
[{erm, [{codex_models, #{<<"openai">> => [<<"gpt-5.4">>],
                         <<"team">> => [<<"team-model">>]}}]}].
```

Replace the example IDs with exact IDs supported by your Codex profile.
The example adds `team` to the selector. Configure that provider separately
in the trusted profile. Only enable providers approved to receive your code
and diagnostics. ERM still requires the same ChatGPT sign-in, filters the
child environment and checks the sandbox. Providers requiring API keys from
the parent environment won't work. If a saved choice is removed, ERM refuses
to send until you select an available model or restore the provider.

## Use the native window

1. Open **Codex work items** in ERM Chat or open **Workbench**.
2. In Workbench, choose **Cards & setup** and then **Show setup** if
   needed. Choose **Trust & open** for a checkout you control. Describe your task,
   select one application scope such as `apps/damage`, and select **New ChatGPT session**.
3. Select **Open in ERM Chat**. Inspect the prefilled request and scope. Edit
   the request if needed. Select **Send to Codex** when ready.
4. Open a second work item to work in parallel. Each window follows its own
   messages, provisional diff and verification status. During a turn, type a
   correction and click **Send update**. ERM checks the active turn ID and
   records the update after Codex acknowledges it. An unconfirmed update
   stays in the composer. Check the conversation before sending it again.
   **Stop** interrupts the turn. Closing the last attached window also stops
   it. Neither action withdraws a candidate that was already submitted.
5. Use **Preview diff** to see the latest provisional changes. Review the
   actual queued candidate in Workbench before acceptance. The ERM desktop
   node processes the queue even after you close Workbench.
6. With **Auto-fix on**, Workbench waits ten seconds before it sends
   eligible verification failures to the original Codex conversation.
   Select **Cancel send** to handle the failure manually. ERM allows one
   automatic attempt per export and queues a changed patch for checks.
   See [automatic fixes](erm_workbench.md#automatic-fixes-in-the-original-codex-thread)
   for eligibility, ECAI hints and controls. For a manual fix, choose
   **Revise** to replace a Codex candidate.
   Choose **Revise with failure** to include a short failure summary.
   If a command exits with a nonzero status, the summary identifies the
   candidate or merged preview, the command and its exit status. EUnit can
   stop during compilation before any tests run. Check the private log in
   Workbench history when available. If the merge stopped before a log was
   created, check the failure reason in the work item's history. ERM never
   attaches full build logs automatically. A changed candidate needs fresh
   verification. Earlier evidence stays in history.
7. For an editable excerpt, choose **Draft report** in Workflow or
   **Report to Codex** under **Cards & setup**. Check
   the draft for private data, edit it and select **Send report to Codex**.
   Pressing Enter in this draft inserts a line break. **Discard report**
   restores your earlier unsent text. **Stop** interrupts preparation or the
   current turn. A retry makes the old report stale even for the same commit.

Use **Resume Codex chat** to reopen an existing candidate's conversation.
For [downloaded patches and failed merge checks](erm_workbench.md#send-a-failure-back-to-codex),
Workbench explains the new chat or follow-up and asks for confirmation first.

Opening a conversation reads local history. A new message resumes its saved
thread. Re-exporting starts a separate conversation and invalidates the old
export. Reopening a failed or interrupted turn never retries the prompt.
If the original Codex rollout has been removed, keep the local record and
create a fresh export for the next attempt.

## Recover after a Codex logout

If ERM asks you to sign in, leave the work item open or reopen it later.
In a terminal as the desktop user, select the same `CODEX_HOME` used by ERM
and run `codex login status`. Run `codex login` with the original ChatGPT
account and workspace. If Codex reports a revoked or reused refresh token
and still shows a stale login, run `codex logout` before signing in again.
This signs out other clients sharing that profile. Never paste tokens or
credentials into ERM Chat.

Review the conversation before sending again. A request recorded locally
may have been rejected before Codex accepted the turn. In that case the
open window keeps your draft. If logout interrupted an accepted turn,
partial edits are set aside on the next attempt. The previous candidate
and saved thread remain available. Send a follow-up or choose **Revise**
explicitly. ERM checks the account again on each send. Signing in or
reopening the window never sends a message.

## Recover a changed workspace

If ERM reports **Codex workspace identity changed**, signing in again will
not help. The private scratch directory no longer matches its recorded
filesystem identity. In the Workbench Codex chat, select **Recover workspace**
and then **Confirm recovery**. Cancel before confirming to leave it untouched.

Recovery runs locally, under the export's session and staging locks. ERM
rebuilds from the pinned export or current Codex candidate, quarantines the
old directory as `quarantine-<id>` beside the active snapshot and validates
the new identity. Unsubmitted scratch edits are not reapplied. The work item,
Git candidate, verification evidence, local conversation journal and remote
thread ID are retained. No account change, new thread, prompt replay or
automatic submission is performed. The next explicitly sent prompt resumes
the same thread; describe any quarantined edits you still need.

Recovery is refused while a turn is running, for a healthy workspace, or
for an unsafe path, invalid marker, revoked trust or superseded export.
Do not delete or rewrite the identity marker to bypass the check.

## Read source when the shell fails

New chats register two read-only tools through the experimental Codex App
Server dynamic tools API. Use **New ChatGPT session** with the same app
scope to get the tools if your thread predates this update. The previous
work item and its candidate remain available for review.

Before sending a turn ERM tests a fixed directory listing in the existing
sandbox. If the command fails, ERM tells Codex to use the snapshot tools.
The command runs with a fixed system PATH and no inherited shell environment.
The probe sends no source text and does not change permissions.

- `erm_list_files` returns a page of exported names. Use `filter` to match
  a literal substring in a path.
- `erm_read_file` reads an exact listed path as UTF-8 text, up to 4 MiB per
  file. To search within that file, pass a case-sensitive literal of 1 to
  1024 UTF-8 bytes as `find`. Each page returns up to 32 non-overlapping
  matches with byte offsets and previews of up to 192 bytes each.

For either tool, pass the previous page's `next_offset` as `offset`.
A null `next_offset` means there are no more results. Keep the same `find`
value when paging through matches. To read the source at a match, omit
`find` and pass the match's byte offset as `offset`. Resumed threads keep
their original tool definitions, so older threads may lack `find`.

Both tools read pinned Git objects from the filtered export, including the
prior Codex candidate when revising it. Edits made during the current turn
appear in the next candidate. Tool results go to the active Codex thread.
The local ERM history records status and conversation messages without
copying tool payloads. Shell commands, edits and verification still depend
on their respective execution environments.

For a native ERM desktop change, specify Erlang/OTP and GTKGS in the
request. Ask Codex to inspect existing windows and configuration access
before editing and to report any missing dependencies.

## Use the standalone CLI

Follow the [migration steps](erm_workbench.md#migrate-existing-tasks) before
upgrading. For automatic verification install the matching ERM desktop node
as well as the CLI. From the trusted checkout root, run the following commands.

```sh
ERM="$HOME/.local/lib/erm-work/bin/erm"
"$ERM" work --version
"$ERM" work trust
"$ERM" work session "Fix the wallet balance display" --app damage
```

Copy the printed ID into ITEM. Before the first automatic build, stage
trusted Rebar dependencies using `"$ERM" work deps` or explicitly fetch
them with `"$ERM" work deps --fetch`. The Codex command sends the work
item's request, streams text to the terminal and queues any valid file edits.
With `--json`, stdout contains a single final result including the thread
ID, answer and submission status.

```sh
ITEM='replace-with-the-work-item-id'
"$ERM" work codex "$ITEM"
"$ERM" work codex "$ITEM" --history --json
"$ERM" work status --json
```

For a follow-up before a candidate exists, run
`"$ERM" work codex "$ITEM" --message "Explain the affected functions"`.
A subsequent request on a saved thread requires a message or an explicit
revision. Run `"$ERM" work watch` to follow verification or add `--once`
to read a single live snapshot. Ctrl+C detaches the observer. Both modes
require an active worker. Use `"$ERM" work worker status` to inspect the
queue, `"$ERM" work worker stop` to drain the active job and disable intake,
and `"$ERM" work worker start` to re-enable it. See
[Persistent verification](erm_workbench.md#persistent-verification) for
profile changes.

```sh
"$ERM" work review "$ITEM"
"$ERM" work review "$ITEM" --preview
"$ERM" work history "$ITEM"
```

Use the preview command after a successful preview is recorded. When main
has advanced, the ECAI engine reconciles overlapping Erlang changes. An
overlapping clause can still require manual review. A stale preview cannot
be used as a current diff. To retry unchanged bytes after fixing dependencies,
run `"$ERM" work retry "$ITEM"`. To change the candidate and include an
available automatic failure summary, run the following command.

```sh
"$ERM" work codex "$ITEM" --revise --diagnostics --message "Fix the reported failure"
```

Omit `--diagnostics` if no automatic failure was recorded. Acceptance,
integration queueing and merging are explicit, separate operations. No
automatic push, installation, deployment or learning run occurs.

## Boundaries and recovery

When **Merge blocked** appears during preview, check **History**. For
overlapping edits, close the idle chat and choose **Resolve conflicts**
on the same work item. Clean proposals resume scoped EUnit. Only files
that still require a decision open in the editor. For a clean
`attribute_context_changed` preview, check the Erlang declarations in
**Merged preview** before accepting. The candidate and conversation stay
with the work item.

While a `Cannot merge` error is in review, ERM Chat hides **Revise with
failure**. The CLI returns guidance for `--revise --diagnostics` and for
`--revise` without a message. Neither starts a turn. You can still write
an explicit revision or edit and send a report.

If Workbench reports **Workbench verifier changed during startup**, the running
verifier and the installed module disagree. The build stopped before
compilation. ERM Chat shows recovery instructions even when reopened
and hides **Revise with failure** while waiting for a retry. The CLI
returns the same guidance for `--diagnostics` without sending a prompt.
Keep the candidate. Once the matching desktop release is installed
and the worker is idle, run
these commands as the desktop user from the trusted checkout.

```sh
systemctl --user restart erm-user.service
"$ERM" work retry "$ITEM"
"$ERM" work watch
```

- Only regular files listed by the pinned export are materialized. ERM
  reconstructs them from Git objects. ERM excludes project-local `.codex`
  entries from the Codex workspace, file list and searches. Those entries
  remain in the base tree when ERM builds a candidate. The agent workspace
  contains no managed working tree, `.git` directory or repository credentials.
- Local execution uses a restricted Codex profile. The export is the only
  writable workspace. Minimal platform reads are allowed. Tool networking,
  extra approvals and enabled MCP servers are refused. The Codex client
  itself needs access to the selected provider and ChatGPT account services.
  An incompatible client stops the turn.
- The bridge uses a temporary supervised worker per export with a cross-process
  lease. A single export can be active in one ERM process at a time. CLI
  history remains readable. Different exports can run concurrently.
- Session records are private, atomically replaced ETF files named
  `codex-<token>.etf` under the repository's Git common directory in
  `erm-work/`. They include prompts, responses, preview excerpts and
  identifiers. Recent history is capped at 256 events and about 6 MiB.
  The Codex CLI keeps its own thread data in its profile.
- Scratch copies live beneath `$XDG_STATE_HOME/erm/codex/<token>/`, normally
  under `~/.local/state`. Following a failed turn, the next request moves
  partial edits into a private `interrupted-*` sibling and reconstructs the
  pinned source plus any current candidate. These copies are retained for
  inspection. Treat them as confidential source.
- Each turn has a one-hour timeout. ERM records only final assistant messages,
  a bounded provisional diff and local outcomes. It reconstructs the entire
  candidate from file bytes, validates the root and export, rejects links,
  executable changes, unsafe or out-of-scope paths and binary patches, and
  enforces the 16 MiB patch limit. A rejected turn cannot silently replace a
  verified candidate. The original checkout and main do not move.
- Automatic verification needs the existing Workbench sandbox, Bubblewrap,
  Linux namespaces, prlimit, Rebar3 and project dependencies. Failure goes
  to review. See [erm_workbench.md](erm_workbench.md) for setup and recovery.

## Offline checks

The Workbench tests compile the bridge with warnings treated as errors.
Their executable Erlang fixture implements the App Server protocol locally.
The separate UI suite exercises the real controllers with a simulated GTKGS
driver. Neither test command sends an inference request.

```sh
escript apps/erm/test/run_workbench_tests.escript
escript apps/erm/test/workbench_ui/run.escript
sh apps/erm/test/chat_isolated/run.sh
```

Protocol references include [Codex App Server](https://learn.chatgpt.com/docs/app-server),
[authentication](https://learn.chatgpt.com/docs/auth) and
[permission profiles](https://learn.chatgpt.com/docs/permissions).

### Expand an existing scope without replacing its conversation

For an exported work item or a Codex-bound candidate in review, checked or
verified state, close the associated ERM Chat window and select the item in
Workbench. Enter the complete comma-separated application list in **Scope**
(for example `apps/erm,apps/ecai`), select **Expand scope**, and confirm.
Alternatively, from the trusted checkout:

```sh
erm work scope "$ITEM" --scope apps/erm,apps/ecai
```

Only expansion is supported: every original application must remain, and
every added application must exist in the pinned base. ERM preserves the
candidate, item ID, thread ID, account binding and local transcript; it issues
a new export token and resets verification/acceptance evidence. Old replies
cannot be applied to the new export. The old journal and workspace remain
available locally for recovery. An active or interrupted session must be
closed or recovered first. No prompt is sent automatically. Reopen ERM Chat
and resume the existing thread; if the server will not resume at the new
workspace path, ERM refuses rather than creating a replacement thread.

All applications in the expanded scope are writable and selected for scoped
EUnit. This does not grant access to the live checkout or its private Git
directory. For a candidate imported from an external patch, first use
**Report to Codex** to establish the candidate's Codex binding.

### Missing verification logs and conflicts

A merge-first failure can happen before any test process starts. New attempts
record a private diagnostic-only log when no verifier output exists. An old
missing log falls back to the durable ledger reason; an existing unsafe log
is not opened. The report distinguishes merge reconciliation from verifier
failure and can include bounded, redacted tracked versions of the conflicting
file (base, main at the attempt, candidate). Review the draft before sending.

Concurrent UTF-8 Markdown and plain-text changes are merged using Git's
three-way line merge only when it returns a clean result. Overlapping edits,
binary content, unknown file types, mode and structural conflicts still
require review. Erlang source continues to use ECAI semantic merging. Retry
does not force a merge, and a successful text reconciliation still requires
normal verification.

### Repair a failed candidate and keep its Codex conversation

Close the item's chat window after any current turn finishes. Review the
replacement as a full diff against the original base. Give it a neutral
filename and omit routing headers. Copy the failed candidate's full object
ID from the reviewed work item. With the updated CLI installed, run

```sh
erm work repair "$ITEM" --patch "$PATCH" --expect-candidate "$FAILED_CANDIDATE"
erm work review "$ITEM"
erm work verify "$ITEM" --profile eunit
```

The patch form of repair requires an unmerged item in review. It explicitly
binds the replacement for future Codex revisions while recording its local
origin. It preserves the original candidate ref, base, scope, worktree, ID,
account, transcript and thread. A new export token invalidates stale replies
and open workspaces. No prompt is sent. A busy chat, an interrupted turn,
a dirty worktree or a different candidate stops the repair. Use the normal
accept, queue and merge steps only after reviewing the verified candidate.
The older export-only repair and follow-up commands have different semantics.
