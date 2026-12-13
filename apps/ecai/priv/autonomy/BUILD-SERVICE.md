# Isolated release build service

`ecai_autonomy_git:run(Review, Grant, WorkflowId)` is a separate standing-policy
publication path. It does not change the review queue's two-person human gate.
It applies a pinned patch to a separate clone, commits it, builds/tests that exact
commit, freezes the artifact, pushes a unique review ref and optionally fast
forwards the granted canonical ref. The developer checkout is never changed.
Existing verifier `validated` statuses or baseline failures do not count as
successful release tests. Compile, EUnit and release creation must succeed in the
new build; CT is additionally required when the grant sets `run_ct => true`.

## Install the fixed worker once

The installation requires the machine owner to provision these resources. The
controller does not grant itself privileges or install its own authority.

* Create a non-login `damage-build` account and a `damage-autonomy-build` group.
  Add the node service identity `damage` to that group. The builder must not
  belong to production credential or wallet groups.
* Make `/var/lib/damage-autonomy/builds` owned by `damage:damage-autonomy-build`,
  mode `2770`. This is a disposable build spool, separate from the private
  controller state directory. Make `/var/lib/damage-autonomy/build-home`
  readable by the builder; candidate writes to this path are not needed.
* Install `ecai_autonomy_builder.beam` and `ecai_autonomy_command.beam` in
  `/opt/damage-maintenance/ebin`, owned by root and not writable by either
  service account. Use the same supported OTP development runtime in the unit
  and the pinned rebar3 toolchain. A release-only runtime without `erlc` is not
  a development toolchain.
* Install `damage-ecai-build.conf` in `/etc/tmpfiles.d/`, and create its runtime
  directory/file with `systemd-tmpfiles --create /etc/tmpfiles.d/damage-ecai-build.conf`.
  This provisions `/run/damage-autonomy/build.lock` owned by root, group
  `damage-autonomy-build`, mode `0660`, under a root-owned `0755` parent. Neither
  service identity may replace or unlink this shared lock inode. The tmpfiles
  configuration recreates it after reboot.
* Install the supplied `damage-ecai-build@.service` in `/etc/systemd/system` and
  reload the system manager. Install `ecai-autonomy-build.rules` in
  `/etc/polkit-1/rules.d/60-ecai-autonomy-build.rules`. The rule authorizes only
  the `damage` identity to start this exact fixed template with a SHA-256 job ID;
  it does not authorize arbitrary units, commands or service-file changes.
* Copy `build.config.example` to `/etc/damage-autonomy/build.config`, root-owned
  and readable by the node and builder. Set actual absolute tool paths,
  release profile/directory and actual builder identity/platform.
* Preseed the development toolchain and Rebar dependency cache. The supplied
  unit has `PrivateNetwork=yes`: model-authored build hooks have no network.
  The builder sees production directories read-only or hidden, has no inherited
  secrets, cannot read the user's home, and writes only its current job path.

Every build unit acquires the same kernel `flock` before starting its Erlang
worker. The lock remains held throughout the build, preventing overlapping builds
even when the controller restarts or a new grant creates another workflow. Lock
waiting is bounded at 1700 seconds. The service deadline includes lock waiting,
so a queued job may have less build time and must never extend its outer deadline.

The hard service deadline is 1800 seconds. `timeout_ms` in build configuration
must be shorter. `TimeoutStartSec`, `KillMode=control-group` and `SendSIGKILL`
terminate all remaining build children if the controller or build VM dies. Do
not remove these bounds or run this worker inside the production Damage VM.

The node's group membership may need a service restart before it can create
builder-readable jobs. Parent spool paths must allow directory traversal by the
builder group. A one-shot service remains active after a successful run so the
controller can reconcile completion after its own restart. Retain the unit's
success state and result until the controller has journaled the built artifact.
Only an operator/retention service should retire completed units and build dirs.

## Configure and grant

Set `ecai` application environment `autonomy_git` to:

```erlang
#{enabled => true,
  state_root => <<"/var/lib/damage/autonomy">>,
  git => <<"/usr/bin/git">>,
  systemctl => <<"/usr/bin/systemctl">>,
  builder_config => <<"/etc/damage-autonomy/build.config">>,
  remote => <<"origin">>,
  git_env => [],
  build_wait_ms => 1900000,
  sync_source_after_deploy => true,
  managed_repository => <<"/var/lib/damage/source-managed">>}
```

`state_root` must be private to the trusted controller, not writable by the
builder. It stores exact-OID checkpoints and frozen artifacts. Git credentials
must be available through a narrowly scoped helper configured by the owner.
The subprocess environment is cleared; `git_env` explicitly restores only the
required non-model-supplied settings. Do not put credentials inside remote URLs.
The unprivileged builder receives only the separate build config's `env`.

The owner grant enables `build_patch`, `push_review` and optionally `promote`
and `sync_repository`.
Scope pins are `node`, absolute `repo_root`, exact `remote_url`, `review_prefix`
(e.g. `<<"refs/heads/ecai/autonomy/">>`) and exact `canonical_ref`
(e.g. `<<"refs/heads/main">>`). Pin the build recipe with:

```erlang
{ok, [BuildConfig]} = file:consult("/etc/damage-autonomy/build.config"),
RecipeSha256 = ecai_autonomy_builder:recipe_hash(BuildConfig).
%% Include build => #{recipe_sha256 => RecipeSha256, run_ct => true}
%% in the ERM standing grant presented to the owner.
```

The measured `platform` map uses `os:type()`'s OS name,
`erlang:system_info(system_architecture)`, `otp_release` and `nif_version` as
UTF-8 binaries. `build.config.example` contains examples, not detected facts.
A mismatch stops packaging. Build metadata records actual OTP/ERTS, `rebar3
--version`, exact `rebar.lock` digest, recipe digest and per-stage output hashes.
Build logs remain local in the job directory; release evidence includes hashes.

Protected changes (authority, wallet/secret/credential code, build configuration,
NFT contracts and migration paths) are rejected before hooks execute. Owner
protected path prefixes add to the hard floor. Such changes require the existing
manual review workflow. The controller cannot broaden this standing grant.

## Restart and failure behavior

Checkpoints persist the committed OID before starting the build and before any
push. A replay queries the exact remote ref; an already-visible exact OID is
success, another OID is a conflict, and an unavailable remote stays unresolved.
Canonical promotion requires the remote to equal the original base; normal Git
push provides fast-forward protection, with no force option. A failed local
activation does not rewind this shared ref: deploy the retained compatible
release and submit a normal corrective commit later.

A crash during initial clone/commit preparation, before a durable checkpoint,
leaves `orphaned_build_directory` and parks the workflow. No candidate hooks have
started at that stage. Inspect/remove that disposable job only after confirming
its service has never started, then retry; the controller will not guess which
partially prepared bytes were approved. Once a preparation checkpoint exists,
build/publication replay is automatic.

The output artifact is an OTP tar.gz repacked with links dereferenced. The
separate activation service re-verifies signed manifest, bytes, archive paths,
platform and data compatibility. A successful build is not an installation.

## Validation performed

EUnit tests exercise literal argv handling, cleared child environment, absolute
command timeout, bounded output, protected paths/ref checks, the actual builder's
fixed stages and failure gates, plus full local bare-Git publication/promotion
and replay. Git integration substitutes only `systemctl`; it does not validate
real machine account permissions, systemd/polkit installation, production build
toolchain, real provider usage or live remote credentials. Verify those on the
target host before enabling the standing grant.

## Keep the learning source current after deployment

For continuous autonomous operation, use a separate clean checkout, for example
`/var/lib/damage/source-managed`. Point both the grant's `scope.repo_root` and
`autonomy_git.managed_repository` at its absolute path, and configure the existing
code runtime repository `working_root` and review `repo_root` to that checkout.
Keep your interactive development checkout separate. The managed checkout must
be on the granted canonical branch and contain no modified or untracked files.

After a healthy deployment the controller may invoke
`ecai_autonomy_git:sync_repository(Grant, WorkflowId)` with the granted
`sync_repository` action and `sync_source_after_deploy => true`. It snapshots the
canonical remote OID, checks the actual remote URL and branch, journals the
intent, fetches into a private local ref and performs only `git merge --ff-only`.
It rechecks authority, branch and cleanliness before merging. Dirty, detached,
divergent or differently configured checkouts stop with an explicit error; no
reset, stash or discarded work occurs.

On success it requests `ecai_codebase_learner:learn_now/0` only when the running
learner's configured working root matches this managed checkout. The next repair
generation can then use the newly published base rather than repeatedly trying
to patch the old commit. The target OID and sync checkpoint survive restart.
If the remote advances during a snapshot fetch, the workflow parks for a fresh
sync decision rather than merging unrecorded bytes.

Build attempt budgets use the review's stable repair `fingerprint`, not its
review ID, source version or model-specific patch SHA. A changed prompt or a new
review for the same incident therefore cannot reset its build allowance.
