# External release maintenance executor

`erm_maintenance_agent` runs in its own **non-distributed Erlang VM**, under a
separate systemd service. It remains available when Damage stops or the desktop
session ends. It accepts authenticated typed release requests, verifies signed
packages, installs immutable OTP releases, checks the loaded commit, and restores
a previously healthy compatible release when activation fails.

This executor does not generate patches, invoke arbitrary model commands, install
OS packages, modify databases, or mint NFTs. Those workflows supply a signed
`ecai_release_package`; their publication and deployment receipts remain separate.
An offline cached rollback does not contact Git, IPFS, Ollama or the blockchain.

## Trust and deployment layout

Install the maintenance BEAM files and their dependencies in a directory outside
the candidate release, such as `/opt/damage-maintenance/ebin`. Required modules are
`erm_maintenance_agent`, `ecai_release_package`, and `jsx` with its supporting BEAM
files. OTP must include `crypto`, `inets`, and their runtime dependencies; the
example service starts the agent directly and does not start the graphical ERM
application or the Damage application.

The supplied `priv/maintenance/damage-maintenance.service` is a reviewed-install
example, not a command that has been run on your host. It deliberately has no
Erlang distribution node name/cookie and no fictitious systemd watchdog setting.
It runs as root so fixed `systemctl` operations and root-owned release selectors
work; its filesystem access is restricted. It must never load BEAM files from a
candidate package or a directory writable by Damage/build users.

Use separate identities for the root maintenance authority, the trusted Damage
coordinator/runtime, and the nonprivileged build worker. Damage and the builder
must not write maintenance code/configuration, private cached packages, release
directories, or the deployment ledger. The integrated delivery controller reads
an owner-configured release signing key outside the repository and builder; this
makes the Damage coordinator a trusted signing authority in this version. The
builder must not read that key. This setup does not protect release signing from
a compromised trusted Damage coordinator. Stronger isolation requires a separate
signer enforcing the release policy independently. Do not share the privileged
maintenance service's Unix write authority or an unrestricted Erlang cookie.

| Path | Owner and access | Purpose |
| --- | --- | --- |
| `/opt/damage-maintenance` | root; no candidate writes | Trusted executor and package verifier |
| `/etc/damage-maintenance` | root; no candidate writes | Fixed configuration, authorization and trusted public keys |
| `/opt/damage/releases` and `/opt/damage/current` | root; Damage read/execute only | Versioned runtime trees and active selector |
| `/var/lib/damage-maintenance` | root, mode 0700 | DETS deployment journal and private package cache |
| `.../incoming/<release_id>` | authorized coordinator writes | Signed `release.json` and basename artifacts |
| `.../inbox` | authorized coordinator writes | HMAC request envelopes |
| `.../outbox` | root writes; coordinator reads | HMAC outcome receipts |
| `/var/lib/damage` | Damage runtime account | Mutable application data; outside release trees |

Create these directories and set permissions before starting the supplied unit.
The example systemd sandbox does not grant access to nonexistent paths. Adapt the
Damage unit to launch `/opt/damage/current/bin/damage foreground` under its runtime
account; `damage-service.example.conf` illustrates the required changes. Configure
its existing runtime secrets/state/log paths outside the immutable release tree.
The exact environment/configuration interface depends on the existing relx
release; do not copy secrets into a distributable signed package.

## One standing authorization

Copy `sys.config.example` to `/etc/damage-maintenance/sys.config`. Pin the actual
service, directories, trusted public key, OS/architecture/OTP/NIF ABI and data/config
schema. Set the real local version URL and add required HTTP smoke/store checks.
Only loopback HTTP URLs are accepted, and version health must contain the exact
signed manifest Git commit in the configured JSON field. A `200` response alone
does not satisfy the version check. The service must run at least one version
check; additional status checks are optional and should reflect actual node needs.

Provision a 32-byte random request HMAC key through a trusted owner process. The
key file must be regular, exactly 32 raw bytes, and unreadable by other users
(mode 0600, or 0640 with a narrowly scoped coordinator group). The key authenticates
typed requests, not arbitrary commands. It is separate from the package signing
key. The integrated trusted Damage coordinator may hold both the request key and
its release signing key. The maintenance service still checks the pinned grant,
package signature and compatibility, but cannot distinguish a compromised trusted
signer from the legitimate coordinator. It accepts no arbitrary commands and
runs deployed code under the nonprivileged Damage account.

The protected authorization file contains an **Erlang external binary term**, not
textual Erlang source. An owner-side Erlang shell can create it once:

```erlang
Authorization = #{enabled => true,
                  grant_id => <<"the-exact-standing-grant-id">>,
                  grant_revision => 1,
                  expires_at_ms => erlang:system_time(millisecond) + 30*24*60*60*1000},
ok = file:write_file("/etc/damage-maintenance/authorization.term",
                     term_to_binary(Authorization, [deterministic])).
```

The caller must already have OS permission to write this root-owned file. The
agent rereads it when accepting a request and immediately before activation.
Disabling it, changing the revision, or reaching expiry blocks new operations;
restoring service after an already admitted failed activation remains authorized.
ERM can also remove existing authority without gaining root write access:

```erlang
erm_maintenance_agent:revoke(GrantId, OldRevision, KeyFile, Inbox),
erm_maintenance_agent:revocation_result(GrantId, Outbox, KeyFile).
```

`revoke/4` returns `{ok, submitted}` after durably writing an HMAC-authenticated
negative-only marker. The separate agent processes markers before queued requests
and again at the activation boundary, storing the maximum revoked revision in its
protected ledger. `revocation_result/3` returns `pending` until the signed
confirmation is available, then `{ok, #{status := revoked, grant_revision := N}}`.
Markers cannot authorize new work, reduce a recorded revocation, or cancel the
rollback already needed to restore service. The ERM/controller should show a
failed/pending external revocation explicitly. Installing a later grant requires
a higher revision and an updated protected authorization file. Removing a marker
or replaying an older marker does not undo a persisted revocation.
The ERM/controller grant must use the same ID/revision. A changed external target
or scope is a new owner decision, not an automatic grant enlargement.

Start with a signed, tested known-good package. A host without a prior healthy
receipt rejects deployment by default. During deliberate bootstrap only, set
`allow_initial_install => true`; the initial install has no managed fallback and
is stopped if health fails. Once it passes, set that option false. Existing
legacy installations are not silently adopted as verified rollback targets.

## Controller protocol

Populate `incoming_root/<release_id>/` with `release.json` and all manifest
artifacts. Filenames must be basenames. The package identifier is the full manifest
SHA-256, not a version label or NFT token number. Request fields are exact:

```erlang
Request = #{action => deploy,             % or rollback
            request_id => <<"64 lowercase hex characters">>,
            workflow_id => <<"incident-workflow-id">>,
            grant_id => <<"the-exact-standing-grant-id">>,
            grant_revision => 1,
            package_id => <<"64 lowercase manifest SHA-256 characters">>,
            artifact_name => <<"damage.tar.gz">>},
{ok, RequestId} = erm_maintenance_agent:submit(
    Request, "/path/readable/by/coordinator/request.key",
    "/var/spool/damage-maintenance/inbox"),
erm_maintenance_agent:result(RequestId, "/var/spool/damage-maintenance/outbox",
                            "/path/readable/by/coordinator/request.key").
```

`result/3` verifies HMAC and request ID, returning `pending`, `{ok, Receipt}` or an
error. `result/2` is available only when the caller relies on protected outbox
permissions for authenticity. `deploy/1` and `rollback/1` are local-process APIs
accepting the same authenticated envelope; passing an unauthenticated request map
is rejected. There is no socket or distributed RPC listener.

A stable request ID may be retried to retrieve its outcome. Reusing it with changed
content is rejected. Submission does not imply activation: inspect `healthy`,
`rolled_back`, `failed`, `rejected`, or `halted` in the outcome. Receipts bind the
workflow, grant revision, actual running commit, release ID, and journal checkpoint.
The protected journal records each intent before the corresponding side effect.
The coordinator should append these receipts to the broader workflow journal.
A healthy receipt includes `monitor_until` in epoch milliseconds. Keep polling
until that window ends: a later regression updates the same request receipt to
`rolled_back` or `halted`, with the actual resulting release. Missing or stale
outbox receipts are reconstructed from durable terminal outcomes on startup.

## Activation and rollback behavior

1. Copy the package into private staging and verify the complete signature,
   manifest identity, every artifact digest and runtime/schema compatibility.
2. For an OTP tar artifact, reject unsafe paths, symlinks/hardlinks, devices,
   FIFOs, duplicate normalized paths, setuid/setgid modes and configured size/file
   excesses. GNU tar `./` prefixes are accepted. Archive generation must dereference
   links; the agent never follows them during extraction.
3. Extract to a fresh private release tree and record a file hash/mode inventory.
   Release files become read-only. Root-owned immutable trees and signed cached
   archives are reverified before rollback. Debian/Arch artifacts can be present
   in the package but are not installed by this executor.
4. Record activation intent, stop the fixed service, atomically rename the active
   symlink, start the service, and run bounded health checks. No command, service,
   URL, executable or filesystem path can be supplied in the request.
5. On failure, quarantine the failed release ID and perform one rollback to the
   previous verified healthy compatible release. Check its health too. If rollback
   fails, park the workflow as `halted`; do not alternate releases forever.
6. During the configured regression window, repeated failed health probes trigger
   the same rollback. There is no perpetual generic host watchdog or resource-
   threshold classifier; ordinary VM crash recovery remains the host service
   manager's responsibility.

The ledger survives executor restarts. An interrupted pre-activation request is
reported failed; an interrupted activation restores its prior verified release.
An interrupted rollback is parked for inspection rather than repeating uncertain
recovery indefinitely. Configured limits are bounded, but service-manager timeout
means its job may still be running; the journal treats the transition as failed
and reconciles through the fixed stop/start rollback sequence.

Active and every previously healthy release are retained in this first version.
There is intentionally no automatic garbage collector: disk retention is safer
than deleting a rollback target without a separately tested retention policy.
Clean abandoned `*.staging` directories only as an owner after reviewing the
journal. A full disk fails staging before stopping the active service.

Changing binaries does not undo database writes, migrations, provider bills,
Git pushes or NFT mints. This implementation permits only packages compatible
with the pinned data/config schema. Migration orchestration and state restore are
outside this executor. A new signed package cannot enlarge its own trusted scope.

## Verification

`erm_maintenance_agent_tests` covers HMAC/shape rejection, compressed request
rejection, tar traversal/link/mode limits, signed package activation, wrong-version
health rollback, replay, restart persistence, explicit rollback, grant revocation,
queued-request revocation, monotonic revocation across restart, altered checkpoint
detection, interruption during activation, and receipt
republication after restart. Its service-manager executable is `/usr/bin/true`
and a local TCP HTTP fixture serves the selected release's commit: these tests
exercise executor transitions without touching the host's real systemd services.
Real Damage startup, actual service sandboxing and power-loss behavior still
require a staging deployment on the operator's machine.
