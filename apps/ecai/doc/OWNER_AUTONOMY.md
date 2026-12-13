# Owner maintenance: recovery, releases, rollbacks and NFT packages

Start with [AUTONOMY_QUICKSTART.md](AUTONOMY_QUICKSTART.md). It provides three
commands for receipt recovery and generates matching settings for full
maintenance. The manual provisioning/configuration sections below remain an
advanced alternative. Do not merge their example paths over a generated setup;
the saved quickstart bootstrap is loaded on every code-security startup.

This implementation adds a standing owner grant to the ECAI/Ollama repair stack.
ERM asks for that grant once. Covered receipt recovery, repair generation,
verification, Git publication, local deployment and compatible rollback then run
without individual approval dialogs. Public IPFS/NFT publication is a separate,
explicit permission. All external effects have stable identities and journaled
intent; an uncertain response is reconciled against the original operation.

The source was integrated against the supplied December 9 ECAI and December 6
ERM snapshots. It has **not been installed on your running Damage node**. See
`AUTONOMY_VALIDATION.md` for executed tests and the remaining host checks.

## Included behavior

| Area | Implemented behavior |
| --- | --- |
| Inference | Bounded receipt enumeration, fenced uncertain/orphan retry approval, durable budgets, admission drain with revision-checked restoration |
| Repair | Existing automatic manager gets a grant gate, stable incident budget, one generation per dispatch; review queue ingestion no longer needs a UI visit |
| Builds | Separate fixed systemd builder, clean clone, exact commit, real successful compile/EUnit/optional CT and release generation; prior baseline warnings cannot authorize release |
| Git | Unique review ref, optional fast-forward canonical promotion, durable OID reconciliation; dedicated clean source checkout advances after a healthy deployment |
| Packages | Canonical manifest, artifact/lock/recipe/evidence digests, measured runtime compatibility, Ed25519 signature, release manual, optional IPFS publication |
| Installation | Separate headless ERM maintenance VM; authenticated typed spool, verified immutable OTP release, fixed service operations, exact-commit health checks |
| Rollback | Previous healthy compatible signed package, offline cache verification, failed-release quarantine, bounded regression monitoring and crash reconciliation |
| NFTs | Release-specific immutable/idempotent contract, full digest binding, serialized fee cap, persisted signed transaction, identical-byte rebroadcast, confirmation/reorg reconciliation |
| Evidence | Synced hash-chained workflow journal, optional signed checkpoints, native ERM status/timeline, private evidence export |

The ordinary human-review approval/publisher rules are unchanged. Automated work
records standing-policy authorization; it does not fabricate a second reviewer.

## Apply the appropriate patch

Use the patch-selection table and commands in `AUTONOMY_QUICKSTART.md`.
The quickstart update is incremental over the prior owner-autonomy package; the
complete patch includes receipt recovery and all autonomy/setup changes. Apply
only the alternative that matches your checkout. A failed check means the current
checkout differs from the supplied snapshot; preserve local changes and rebase.
Receipt message protocol changes require a controlled node restart.

Run the project build and tests with your development OTP/rebar3 toolchain before
installing. The source archive supplied here does not include the complete root
umbrella build configuration/dependencies, so a full Damage release was not built
in this workspace.

## Provision the host once

Follow the shipped installation files in this order:

1. `apps/ecai/priv/autonomy/BUILD-SERVICE.md`: fixed trusted builder BEAMs, separate
   `damage-build` account, cached development toolchain, systemd template and the
   narrow start permission. Set the measured platform, not the example values.
2. `apps/erm/doc/MAINTENANCE_EXECUTOR.md`: independently installed maintenance VM,
   immutable release directories, spool, root-protected service configuration and
   known-good signed bootstrap package. Point the Damage service at the immutable
   current-release selector. Keep mutable DETS/config/secrets outside releases.
3. Use a **separate clean managed checkout** as the configured learning/review
   repository. The same path must appear in the grant and `autonomy_git` config.
   Your working development checkout can remain dirty. Configure the existing
   `ecai_code_runtime_config` repository/review roots to the managed checkout.
4. Configure keys and standing scope below, then authorize the resolved profile
   through ERM. Keep the external installer's authorization ID/revision aligned.

The build service runs without production credentials or network and can write
only its job directory. The Damage coordinator is trusted and holds the release
signing capability in this version. The separate root installer never loads
candidate code. These checks do not contain a compromised trusted coordinator;
they enforce the configured execution/deployment boundaries. A separate signing
authority is not implemented here.

Do not start the maintenance service until its example `enabled => false` is
replaced by a complete host configuration. Retain its separately installed
trusted BEAMs across Damage upgrades; do not point its code path into the active
candidate release.

## Prepare keys and resolve a profile

The low-level `keys/1`, `profile/1` and `write_profile/2` helpers below write new
files only; they do not install units, enable grants or touch the running pool.
The quickstart's separate `enable/2` call does accept a standing grant.
The parent directory must exist
and the selected key directory must not already exist:

```erlang
{ok, KeyInfo} = ecai_autonomy_setup:keys("/secure/owner/ecai-autonomy"),
PublicKeys = maps:get(public_keys, KeyInfo).
```

This creates `owner.cap`, `request.key`, `release.key`, `journal.key` and a public
key configuration. Private files are raw bytes, mode 0600. Provision the request
key for the installer and coordinator using the permissions in its guide; only
public keys go into trust maps and packages. Do not put these files in Git.

Resolve the actual Git push URL, current canonical branch, node name and installed
builder recipe before displaying the grant:

```erlang
{ok, Grant} = ecai_autonomy_setup:profile(#{
    owner => <<"Steven">>,
    id => <<"threadripper-owner-maintenance">>,
    repo_root => <<"/var/lib/damage-autonomy/source">>,
    builder_config => "/etc/damage-autonomy/build.config",
    release_root => <<"/opt/damage/releases">>,
    provider_nodes => [<<"ollama_pro">>],
    compatibility => #{data_schema_min => 1, data_schema_max => 1,
                       config_schema => 1},
    run_ct => true,
    valid_days => 30
}),
ok = ecai_autonomy_setup:write_profile(
    "/secure/owner/ecai-autonomy/owner-grant.config", Grant).
```

The schema numbers are an example: set the real compatibility contract for the
node's data and configuration. The helper offers ten ambiguous inference retries
per UTC day, one per logical receipt/incident, two repair generations per finding,
two builds per finding, and one activation per workflow. The ERM dialog displays
these permissions and duplicate-usage acceptance before installation. Changing a
prompt/model does not replenish a stable incident's allowance.

The optional `nft` setup option must include `publish_public => true`, explicit
per-transaction/daily fee ceilings, and `scope => #{network_id, contract_id,
recipient, issuer}`. See `RELEASE_PACKAGE_AUTONOMY.md`; no contract, wallet,
recipient, current gas price or fee amount is invented by the setup helper.

## Configure the coordinator

Merge these environment entries into your existing `ecai` application config.
Use real absolute paths and the public keys returned above. They are configuration
fragments, not a replacement for the existing `sys.config`:

```erlang
{autonomy_enabled, true},
{autonomy_state_root, "/var/lib/damage/autonomy"},
{autonomy_interval_ms, 30000},
{autonomy_owner_token_file, "/secure/coordinator/owner.cap"},
{autonomy_journal_signing_key_file, "/secure/coordinator/journal.key"},
{autonomy_journal_key_id, <<"owner-audit-key">>},
{autonomy_trusted_release_keys, #{<<"owner-release-key">> => ReleasePublicKey}},
{autonomy_git, #{enabled => true,
    state_root => <<"/var/lib/damage/autonomy">>,
    git => <<"/usr/bin/git">>, systemctl => <<"/usr/bin/systemctl">>,
    builder_config => <<"/etc/damage-autonomy/build.config">>,
    remote => <<"origin">>, git_env => [], build_wait_ms => 1900000,
    managed_repository => <<"/var/lib/damage-autonomy/source">>,
    sync_source_after_deploy => true}},
{autonomy_delivery, #{enabled => true,
    incoming_root => "/var/spool/damage-maintenance/incoming",
    signing_key_id => <<"owner-release-key">>,
    signing_key_file => "/secure/coordinator/release.key",
    request_key_file => "/secure/coordinator/request.key",
    inbox => "/var/spool/damage-maintenance/inbox",
    outbox => "/var/spool/damage-maintenance/outbox"}}
```

`ReleasePublicKey` above denotes the actual raw 32-byte public key in an Erlang
configuration term; variables are not valid in a consulted config file. The
private authority path must be readable only by the intended trusted identity.
The journal file contains operational evidence; do not publish it indiscriminately.

After the controlled restart, `autonomy_enabled` starts the services but grants
no work by itself. In the authenticated ERM desktop session:

```erlang
erm_autonomy:start("/secure/owner/ecai-autonomy/owner-grant.config",
                   "/secure/owner/ecai-autonomy/owner.cap").
```

For a separate ERM node, configure `erm.autonomy_damage_node` to the existing
trusted Damage node atom. The profile's node scope must match it. No grant endpoint
was added to the unauthenticated ERM HTTP module route.

Click **Authorize profile** once. The external installer's root-owned authorization
file must name the returned grant ID/revision and expiry. That file is a deployment
ceiling established during host setup, not permission for the coordinator to edit
systemd or enlarge its own scope. A replacement grant revision requires aligning
that ceiling for new deployments. Routine work within a revision needs no dialog.

## Check operation and stop it

```erlang
ecai_autonomy_controller:status().
ecai_autonomy_controller:jobs().
ecai_autonomy_controller:run_now().
ecai_ollama_pool:status().
ecai_release_nft:status().
```

`active_leases = 0` means no currently leased inference work; it does not mean all
historical `sent`/`uncertain` receipts vanished. Recovery keeps those receipts and
their attempt history. The normal scan or repair consumes an approved retry on
its next pass. A provider health probe is not an end-to-end generation test.

`Pause new work` stops new controller jobs; already admitted work can finish.
Use **Revoke grant** to close subsequent action boundaries. Revocation also submits
a signed negative-only marker to the external installer, including requests already
queued there. ERM shows submission separately from the installer's persisted
revocation acknowledgment. An in-progress recovery rollback can still complete.

For a workflow ID shown in ERM, enter it in the timeline field and press Return,
or use these read-only calls:

```erlang
ecai_workflow_journal:events(WorkflowId).
{ok, Bundle} = ecai_workflow_journal:export(WorkflowId),
ok = ecai_workflow_journal:verify(Bundle).
```

Exports include the global chain needed to validate cross-workflow links. Signed
checkpoint verification additionally needs the independent audit public key:

```erlang
ecai_workflow_journal:verify_checkpoint(
    maps:get(checkpoint, Bundle), #{<<"owner-audit-key">> => AuditPublicKey}).
```

Hashes/signatures establish integrity and the configured publisher's claim; they
do not prove tests were complete, code is safe, or an NFT owner may install code.

## Operational boundaries

* The supplied Ollama snapshot enabled only `ollama_pro`. Recovery does not enable
  disabled local machines or invent fallback credentials. Configure/test an
  allowed local provider if cloud-outage independence is required.
* Only OTP tar releases are activated. Debian/Arch files can be represented and
  signed in a package; this executor does not run their installers as root.
* Rollback preserves remote Git history and NFT history. It does not reverse
  DETS/schema changes, payments, provider usage or chain transactions. Incompatible
  migrations and authority changes remain outside the automatic patch scope.
* After a failed rollout, the installed release can roll back while the remote
  canonical branch still contains the failed commit. Use the ordinary corrective
  repair/revert path; no force-rewind is performed automatically.
* Healthy releases and build evidence are retained. Automatic garbage collection,
  arbitrary host repair and unattended migration rollback are not implemented.
* Reconciliation retries back off and eventually park one workflow; they do not
  delete receipts or loop indefinitely. Public NFT anchoring requires configured
  Kubo/IPFS and chain access; the signed local package can be permitted to install
  while confirmation is pending.

No public Git push, package publication, NFT mint, host service change or live
deployment was performed while preparing this implementation.
