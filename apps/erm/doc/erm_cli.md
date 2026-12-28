# ERM command-line entrypoints

## Display manager and sessions

After installing the desktop package, run `sudo erm-dm check` to verify
the greeter. Run `sudo erm-dm enable`, confirm, then run `sudo erm-dm status`.
Look for `ERM login selected for next boot: yes` and reboot when ready.
`sudo erm-dm restore` returns to the saved boot settings at the next reboot.

Use these commands as the logged-in user.

| Command | Effect |
| --- | --- |
| `erm-session check` | Validate the graphical login and session bus |
| `erm-session start` | Start or resume ERM in this desktop |
| `erm-session status` | Show the user service status |
| `erm-session tty` | Start the full desktop on a free local console. Quitting ends that console login. |

The packaged CLI also accepts `erm dm` and `erm session [start|check|status]`.
Use the hyphenated commands if a per-user Workbench installation shadows
`/usr/bin/erm`. Always use `erm-session tty` directly so Xorg keeps its
controlling terminal. To start the full desktop through SDDM, choose
**ECAI Desktop (herbstluftwm)** at login.

## Installation and apps

Build/install the standalone package through
`apps/erm/packaging/userspace/build.sh pkg --target arch` (or `deb`/`rpm` on
the matching distribution). For a tar release use `build.sh tar`, extract it,
and run `sudo ./share/erm-user/install.sh`. Building alone does not update
`/opt/erm-user`. Restart an already-running older user service after installing:

```sh
systemctl --user restart erm-user.service
erm status
erm apps
erm lens
erm shell
```

Run desktop commands as the logged-in desktop user. `erm start` imports a
validated graphical session through `erm-session`; it reports if the session
gate skipped startup. `erm APP` does not start or restart the service, and
reports a useful error when it is absent. For a fresh installation the normal
graphical autostart hook already starts the service.

The [verification worker](erm_work_node.md) starts inside the desktop node
for available, trusted checkouts. Upgrading from v3 requires draining any
old standalone worker before installing the new release. See
[Migrate existing tasks](erm_workbench.md#migrate-existing-tasks).
Updating the optional per-user CLI alone leaves the node unchanged.

| Command | Effect |
| --- | --- |
| `erm apps` | List the packaged app catalog, even with the service stopped |
| `erm appearance` / `erm open appearance` | Open [Theme & Appearance](erm_appearance.md) to customise ERM apps |
| `erm lens` / `erm open lens` | Reveal or launch the Lens feed |
| `erm robotics` / `erm open robotics` | Open [ECAI Robotics Lab](ecai_robotics_lab.md) or return to the active experiment |
| `erm workbench` | Open the native [ECAI Workbench](erm_workbench.md) dashboard |
| `erm work trust` / `erm work repos` | Remember this checkout root or list saved repositories |
| `erm work session "task" --app damage` | Export a private snapshot for one ChatGPT conversation |
| `erm work codex ITEM` | Send the exported request to [Codex in ERM Chat](erm_codex.md) |
| `erm work codex ITEM --history` | Show local Codex history without making a model request |
| `erm work watch` | Observe verification on the running ERM node. Ctrl+C disconnects the observer. |
| `erm work watch --once` | Read one live snapshot. Both watch modes report an offline worker and leave the queue unchanged. |
| `erm work worker start` / `status` / `stop` | Enable automatic processing, inspect the worker, or drain and disable it for this repository. |
| `erm work scan` | Match downloaded replies and queue them once. |
| `erm work review ITEM --preview` | Review the semantic merge against current main |
| `erm work hint "task title"` | Show the next step and a command for a specific work item |
| `erm work --help` | Manage work in a trusted checkout through the native Erlang CLI |
| `erm chat` | Open ECAI conversations |
| `erm locate` / `erm open locate` | Search local paths, inspect history and find duplicate files. The bundled herbstluftwm shortcut is Mod+Ctrl+F. |
| `erm locate status` | Show the watcher state, rescan schedule and last scan time |
| `erm locate reload` | Reload Locate settings without restarting the desktop |
| `erm dj` | Open ECDJ controls |
| `erm games` / `erm open games` | Open the native game library and launch settings |
| `erm games-ecai` / `erm open games-ecai` | Open ERM Games with ECAI selected. Choose a game and launch it in the window. |
| `erm gym` / `erm open gym` | Open [Gym](erm_gym.md) for solo or trainer-led sessions |
| `erm shop` / `erm open shop` | Open [Shop](erm_shop.md) for Lightning checkout and receipts |
| `erm player` | Open MPV controls |
| `erm maps` | Open Maps; requires the native libshumate capability |
| `erm anatomy` | Open the anatomy viewer |
| `erm voice` | Open voice status and training controls |
| `erm node-unlock` | Check the local DamageBDD node and enter its password when locked |
| `erm shell` / `erm-shell` | Attach to the running user VM's console |
| `erm shell --reconnect` | Wait for/reconnect to the service console |
| `erm start`, `erm status`, `erm stop` | Control the user service |
| `erm logs`, `erm check`, `erm credentials` | Run the existing packaged helpers |

Search for `games ecai` in ERM Applications or Home to reveal **ERM Games - Launch with ECAI**.
Desktops that expose application actions also offer **Launch with ECAI** on the ERM Games icon.
The primary icon and `erm games` keep their usual behavior.

Only one console attachment is allowed; detach an existing tmux console with
Ctrl-D before attaching elsewhere. Ctrl-D leaves the VM running; `q().` and
`halt().` stop it. No arbitrary MFA, expression, node name or cookie is accepted
by the command interface.

The host escript launches the bundled ERTS with the sanitized `desktop_clean.boot`. It does not start a
second full desktop VM. Its fixed Erlang client sends a bounded framed command
to the running userspace supervisor's `cli.sock`. The directory must be a real
user-owned directory with mode `0700` and the socket must be user-owned with
mode `0600`. Runtime precedence matches `erm-user`: `ERM_USER_RUNTIME_DIR`, then
`$XDG_RUNTIME_DIR/erm-user`. The client never creates runtime directories.
The endpoint is absent from greeter, session-host and system Damage runtimes.
Opening an app is bounded; a timeout can mean the app is still starting.

Installation stages `bin/erm` and a relative `bin/erm-shell -> erm` alias, then
creates exact `/usr/bin` links into `/opt/erm-user/bin`. It refuses conflicting
commands rather than replacing them. The native FPM adapter embeds final-removal
cleanup; it preserves replacement releases and unrelated command files/links.

## ECAI Locate

`erm locate` opens the full catalogue. The bundled `elocate` command reads
the same index as the desktop when run by the same user with the same state
directory. Use `elocate --status` for root and file counts. Keep standalone
`--paths-only` indexes in a separate `ECAI_LOCATE_HOME`.

`systemctl --user reload erm-user.service` runs `erm locate reload` for the
current desktop session. A successful reply means ERM accepted the reload.
Background work continues asynchronously. Run `erm locate status` to check
the current state. The interval is in seconds, `rescan_at` uses local time
(`off` if unset), and `last_scan` is in Unix seconds or `never`.

Use **Folders** to add an absolute path or select a saved folder. With SHA-256
enabled, **Index folder** reads file contents to support duplicate checks.
Turning hashing off for a folder keeps previously recorded digests in history.
**Update all** refreshes the registered online folders. An in-progress scan
continues if you close the window.

Search starts after three characters. Press Enter for shorter patterns. Results
are limited to 100 rows. **History** shows recorded path changes. Select a
hashed version and choose **Find this version** to check current files against
that digest, even after a rename. **Duplicates** checks non-empty files and
counts hard links to one file once. **Copy path** places the literal path on
the clipboard, including any unusual characters.

## Focused validation

From the repository root with a development OTP on PATH:

```sh
escript apps/erm/test/run_cli_tests.escript
escript apps/ecai/scripts/test_locate.escript
python3 apps/erm/test/test_cli_wrapper.py
python3 apps/erm/test/packaging_install_isolated/test_setup.py
python3 apps/erm/test/desktop_isolated/test_packaging.py
python3 apps/erm/test/release_packaging_isolated/test_build.py .
python3 apps/erm/test/release_packaging_isolated/test_fpm_hooks.py .
```

The isolated Erlang suite validates dispatch, framing, bounded reads, shutdown,
and runtime path restrictions. It exercises the same framing over loopback TCP
in a TEST build; production has no TCP listener. Native AF_UNIX integration is
explicitly skipped when the test host forbids Unix sockets. The real package
archive checks need FPM and bsdtar; fixture tests do not produce a distributable
native package.

### Adaptive verification pool

The desktop node supervises a pool of independently leased automatic verifier
jobs. Existing installations remain at one worker with four BEAM schedulers
until configured. In Workbench's trusted checkout view, set **Verifiers**
and **Schedulers/job** and press **Apply**. Or use:

```sh
erm work worker pool --workers 2 --schedulers 8
erm work worker status
erm work watch --once
```

The settings are persisted beside the shared Git ledger
(`worker.pool.json`); linked worktrees use the same policy. Settings apply
to future admissions, not to already running jobs. Stop worker drains all
active jobs, while Abort checks revokes only the selected attempt.

Optional node-level `sys.config` (Erlang application environment):

```erlang
{erm, [{work_verification, #{enabled => true, profile => eunit,
    pool => #{max_workers => 1, schedulers => 4, host_max_workers => 4,
              reserve_gib => 12, worker_gib => 8, thermal_c => 80}}}]}
```

The desktop node enforces the host-wide slots/scheduler budget across its
trusted repositories, reserves CPU headroom and estimated RAM for each
admitted job, and defers new jobs at high CPU load or CPU temperature.
When CPU temperature is not available it is displayed as unknown; RAM
and CPU admission still apply. Memory sizes are admission estimates, not
hard cgroup memory limits. The Linux cgroup-v2 limits are used where
available; the policy cannot guarantee resources against other processes.
Current jobs finish normally when admission pauses. The offline sandbox,
dependency cache's private staging and atomic read-only pack publication,
and wall-time limit are retained. The standard cumulative CPU limit scales
with the scheduler allocation; manual verification retains its original
limit. No additional payouts or remote workers are enabled by this setting.

Manual verification/merge remains exclusive with automatic jobs in the
same repository. Drain them first. Upgrade all local Workbench clients and
the node together: older clients know only the previous exclusive-lock
protocol. Do not manually delete lease files. If downgrading, stop the
pool and confirm zero active jobs first.

### Verification mode

**Fail fast** is the default for new and existing verifier-pool settings.
In Workbench, select a trusted checkout, click **Failure handling** to
switch between **Fail fast** and **Collect all failures**, and press **Apply**.
The setting is shared by all worktrees of that checkout and affects new
verification attempts only. The CLI uses the same persistent policy:

```sh
erm work worker pool --workers 2 --schedulers 8 --mode fail_fast
erm work worker pool --workers 2 --schedulers 8 --mode collect_all
erm work worker status --json
```

Omitting `--mode` preserves the saved selection. For a node-wide default,
set `verification_mode => <<"fail_fast">>` or
`verification_mode => <<"collect_all">>` in the existing `pool` map.

In fail-fast mode, the offline EUnit subprocess receives a trusted OTP
event reporter. The first reported error, skip or cancellation (including
test timeout or fixture setup/cleanup failure) emits the source, reason and
completed-test count, then exits nonzero. Bubblewrap reaps that attempt's
private process namespace; ERM retains its log and records the existing
`auto_failed` event and `review` state. The candidate is never accepted and
any later verification phase is not attempted. The slot becomes available to
the next queued item; independently running jobs are unaffected. EUnit
may have already started concurrent tests before reporting a failure;
the failing VM and its private namespace are stopped rather than waiting
for them to complete. Collect-all mode uses the usual EUnit reporting and
remains a failing result if any test fails. Structural/compiler/native
build failures, sandbox errors and wall-time limits stop both modes.

No candidate files or Rebar settings are rewritten. The reporter is
loaded from the same installed release as the verifier. Upgrade CLI and
desktop node together and restart the ERM user service after installation.

### Verification order (merge-first)

Set **Verification order** in the Workbench verifier pool and press
**Apply**. This setting is independent of **Verification mode** (failure
handling). Existing repositories retain **Candidate first** by default.

```sh
erm work worker pool --workers 2 --schedulers 8 --mode fail_fast --strategy merge_first
erm work worker status --json
# Restore the previous order without changing failure handling:
erm work worker pool --workers 2 --schedulers 8 --strategy candidate_first
```

- **Candidate first**: the automatic worker checks the original candidate
  first. If its base differs from current local main, it also checks the
  ECAI merged preview, but only after the original passes. Explicit
  full-profile manual verification retains its original single-candidate
  behavior.
- **Merge first**: when main has advanced, create a private semantic
  merge of the pinned main and immutable candidate, then verify that
  combined commit directly. Do not execute the original candidate
  separately. When the candidate already uses current main as its base,
  verify it once, without creating a merge commit. Both the automatic
  worker and manual full-profile verification honor this choice.

A semantic conflict stops merge-first verification before tests begin;
a failed preview remains in review with its own log. A successful
preview records both pinned parents, the tested commit, strategy, and
failure mode. Use **Merged preview** (or `erm work review ID --preview`)
to inspect changes relative to the pinned main. Neither the preview nor
verification modifies the worktree, candidate branch, or main. The
automatic worker requeues a successful attempt if main moves during
verification; manual verification requires a retry instead. A stale
merge-first result cannot be accepted. The final merge continues to
construct and verify a fresh, clean integration against current main
before updating its ref; preview verification never replaces that gate.

Omitting `--strategy` preserves the saved choice. For a node-wide
default, set `verification_strategy => <<"merge_first">>` in the existing
`pool` map. Both choices are snapshotted when a job is claimed, and a
change affects future attempts. The optional `verify --module` diagnostic
continues to inspect the immutable candidate and cannot change the
work item's acceptance evidence. Upgrade the CLI and desktop node
together before selecting the new setting.

### Idempotent requests and resuming a workflow

Supply one stable request ID per intended ChatGPT session. Reuse it when
retrying after a timeout, process interruption or ambiguous command exit.
The ID is local to the Git common directory and bound to the original
description, scope, operation and security selector.

```sh
REQUEST_ID="$(uuidgen)" # save this before retrying; never regenerate it on retry
ITEM=$(erm work session "Repair the verifier" --app erm --request-id "$REQUEST_ID" --json | jq -er '.id')
erm work resume "$ITEM" --patch ~/Downloads/erm-verifier.patch
```

The reservation records the request ID atomically before creating the
worktree. A repeated request returns the existing item (and its current
export, if still exported), or completes an interrupted initial
reservation. It does not replace an exported token or reset an advanced
candidate. A different description/scope/operation with the same ID is
rejected. Use a different ID for another intentional session even if
its title is identical. Without an explicit request ID, each CLI
session invocation is a new logical request. Workbench persists an
unacknowledged draft's ID before submitting it and reuses the ID on
retry of that same draft, including after a window restart. Successful
creation consumes the draft so a later identical description can
create a separate item.

`resume ITEM [--patch FILE]` loads the current durable state, restores an
interrupted reservation, exports if necessary, imports an explicitly
specified patch, prepares it, and schedules an unattempted candidate
once. The active worker determines the verification profile. Repeated
explicit imports of the same patch into the same current item/token
return the existing item; a different target, stale token, or implicit
duplicate is not silently accepted. A previously failed or aborted
verification remains available for review; use explicit `retry ITEM`
to schedule another attempt. Resume never accepts, queues for merge,
merges, overwrites a conflicting patch or retries a failed build without
approval. If the patch was already received, `resume ITEM` needs no
local patch file.

### Ledger lock wait

The Workbench pool's **Ledger wait (ms)** field controls how long each
new ledger/request-lock acquisition waits. The default is 30000 ms;
the valid range is 100–300000 ms. Apply persists the value for the
repository and all linked worktrees.

```sh
erm work worker pool --workers 2 --schedulers 8 --lock-timeout-ms 30000
erm work worker status --json
```

Omitting `--lock-timeout-ms` preserves the saved value. The node default
can be set using `lock_timeout_ms => 30000` in the existing `pool` map.
The wait uses a monotonic deadline, cancellable exponential backoff
(up to 1 second) and jitter; a timeout reports elapsed time and observed
lock owner, and never removes a live owner's lock. New operations read
the saved limit. This is a wait budget per acquisition, not a timeout
for a build or the entire multi-stage workflow. Other internal locks
keep their existing independent budgets.

Keyed session archives and optional title inference run outside the
ledger critical section. The resulting export is published only if the
item still matches the original snapshot, using the freshly read ledger
to preserve unrelated changes. A timeout before publication discards
the unrecorded archive. A hard process exit or ambiguous filesystem
write can still leave an unrecorded archive; `doctor` reports orphan
exports. Recovery never guesses which orphan to adopt. Worktree
creation, legacy explicit export/prepare, and exclusive manual
verification/integration still use existing ledger transactions.
Install matching CLI and desktop releases before using the new policy.
