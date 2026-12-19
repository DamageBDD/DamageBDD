# ERM Workbench v4 on a user desktop

The desktop service owns verification. You can close every terminal and
Workbench window. The next matching download will still enter the queue.
A desktop logout may stop the user service. At the next service start, ERM
recovers interrupted attempts from the ledger. Nothing here enables lingering.

## Upgrade an existing installation

Run commands as the desktop user from the full DamageBDD repository.
Keep the existing Damage configuration, identity directory, token file,
Git metadata and XDG state. There is no data migration for v3.

1. If the old v3 worker is running, use the **old CLI** to run
   `erm work worker stop` in each trusted repository. Check
   `erm work worker status --json` and wait until stopped. Close old
   Workbench windows. Earlier releases without the worker command can skip
   this step once existing builds finish.
2. Apply the v4 source upgrade. Choose one method.

   ```sh
   escript ~/Downloads/erm-work-node-v4.escript check &&
   escript ~/Downloads/erm-work-node-v4.escript apply
   ```

   The updater checks known earlier file versions individually, skips matching
   files and stops on unfamiliar edits. It never stages or commits changes.
   For a clean v3 source tree the equivalent Git patch is
   `erm-work-node-v4.patch`. Use `git apply --check` before `git apply`.
3. Build the matching ERM desktop release. The CLI installer alone cannot
   install a supervisor in an existing node.

   ```sh
   git diff --check
   escript apps/erm/test/run_workbench_tests.escript
   apps/erm/packaging/userspace/build.sh release
   ```

   Use the release directory printed by the build. The desktop build needs
   the parent rebar configuration, `apps/erm_user`, the ECAI sources and
   the desktop build prerequisites. An exported app snapshot alone is
   insufficient. See the [userspace packaging guide](../packaging/userspace/README.md).
4. For a managed Arch package, use the existing package workflow instead of
   copying over package-owned files. Build with
   `apps/erm/packaging/userspace/build.sh pkg --target arch`, install the
   resulting package using your normal package manager and restart
   `systemctl --user restart erm-user.service`. Keep the existing login
   manager. A system-wide package installation can require administrator
   approval. Routine desktop use requires none.

### User-only deployment with an existing erm-user.service

Use this alternative when the existing system package supplies the graphical
session and you want to test your own build without modifying `/opt`. Copy
the **complete** output directory to an unused private location. Check the
release path against the build output. Run each step only if the previous
step succeeded.

```sh
release="$PWD/_build/prod+erm_user/rel/erm_user"
target="$HOME/.local/lib/erm-user-v4"
test -x "$release/bin/erm-user" &&
    install -d -m 700 "$target" &&
    test -z "$(ls -A "$target")" &&
    cp -a "$release/." "$target/" &&
    "$target/bin/erm" work --version
```

In `systemctl --user edit erm-user.service`, preserve any existing overrides
and add the following service settings. The empty directives reset the
previous commands. Retain the installed graphical session condition and
security settings. Keep the original service as the single owner.

```ini
[Service]
ExecStart=
ExecStart=%h/.local/lib/erm-user-v4/bin/erm-user foreground
ExecReload=
ExecReload=%h/.local/lib/erm-user-v4/bin/erm locate reload
```

```sh
systemctl --user daemon-reload
systemctl --user restart erm-user.service
systemctl --user status erm-user.service
"$HOME/.local/lib/erm-user-v4/bin/erm" work worker status --json
```

Use this release's `bin/erm` for the desktop and CLI. To roll back, drain
verification, remove only the overrides added above, reload and restart the
user service. A user override will keep taking precedence over later system
package updates until removed.

### Check the running node

Check for an older CLI with `type -a erm`. If your v3 archive in
`~/.local/lib/erm-work/bin` still takes precedence, update that archive with
`escript apps/erm/packaging/userspace/install-work.escript install --link`
or use the matching release's `bin/erm` explicitly. The optional CLI archive
delegates commands outside `work` to the system desktop in `/opt/erm-user`.

```sh
erm work --version
erm work repos
erm work worker status --json
erm work watch --once
erm work watch
```

Look for `ERM node worker v4` in the CLI banner and `"host":"erm_sup"`,
`"state":"running"` and your numeric UID in the live snapshot.
`pid` identifies the ERM BEAM. The systemd main process may be its console
wrapper. A local, undistributed VM can report `nonode@nohost`. The service
does not register a new Erlang node or require a distribution cookie.
Press Ctrl+C and reattach. A still-running attempt keeps its job ID and log.

If no repository appears, inspect the checkout first, then run `erm work trust`
at its root. Trust enables automatic intake. If `policy_enabled` is false,
inspect the local policy and use `erm work worker start` to re-enable a
deliberately stopped queue. Set environment overrides on the user service,
including `ERM_WORK_DOWNLOADS` and `ERM_WORK_DEPS` when needed. The service
and CLI must use the same XDG state directory.

## Identity and authorization

One package can ship two independently managed user services. Start the
existing Damage service once with its existing state directory and encrypted
keypair. Keep the ERM desktop in its own process. The standalone ERM release
does not start another Damage application. The CLI uses private worker
snapshots. Avoid granting distributed Erlang access for a status request.

| Identity | What owns it | What survives an upgrade |
| --- | --- | --- |
| Linux account | The user manager runs both processes under the login UID | File ownership and user permissions |
| ERM node | The existing ERM VM and supervisor | Its configured name and user configuration. PIDs can change. |
| Damage node | Damage's persisted keypair and configured state | Its public identity if the same keys and state are retained |
| ERM principal in Damage | A per-user bearer credential and explicit operation grant | Its authorization until the grant is changed or revoked |

A desktop login alone gives no application-level permission to unlock a
wallet. ERM already offers a masked unlock dialog. Damage checks the grant
and validates the existing node password. If the dialog reports an
uninitialized node after an upgrade, stop and check the original state path
and public identity before initializing anything.

### Optional same-user bridge

Skip this setup if the existing bridge already works. No bridge credential
is needed for verification. The following example assumes Linux UID 1000,
home `/home/steven`, default XDG config and a Damage user service. Substitute
actual absolute paths from `id -u`, `$HOME` and `$XDG_RUNTIME_DIR`. Erlang
configuration files do not expand shell variables.

Give the Damage user service a private runtime directory, e.g.
`RuntimeDirectory=damage-erm` and `RuntimeDirectoryMode=0700` in its existing
user unit. Keep the socket beneath that directory. The bridge implementation
allows a multi-user socket, so the private parent is important. Preserve any
other runtime directories and their required modes.

Merge the following option into Damage's **existing** application options.
Do not replace the rest of the configuration.

```erlang
{erm_bridge, #{enabled => true,
               socket => "/run/user/1000/damage-erm/bridge.sock",
               grants_file => "/home/steven/.config/damage-erm/erm-users.config"}}
```

Merge these options into the respective sections of
`~/.config/erm/user.config`. Keep that file private. The user ID must be
the actual UID running Damage. Keep a separate service UID when one is already
in use.

```erlang
[{erm_user, [{bridge_socket, "/run/user/1000/damage-erm/bridge.sock"},
             {bridge_server_uid, 1000}]},
 {erm, [{work_verification, #{enabled => true, profile => eunit}}]}].
```

Provision from the desktop account. Use `erm credentials` to create or
reuse the private token. Only the printed SHA-256 digest goes into the grant.
For a new grant, replace the placeholder below with that 64-character digest.

```sh
install -d -m 700 "$HOME/.config/damage-erm"
erm credentials
digest='REPLACE_WITH_PRINTED_SHA256'
escript apps/damage/scripts/erm_bridge_grant.escript \
  --id "$(id -un)" --gid "$(id -g)" --sha256 "$digest" \
  --grants-file "$HOME/.config/damage-erm/erm-users.config" \
  --ops ping,status,capabilities
```

Reload the user manager after changing a unit. Restart the actual Damage
user service during a suitable maintenance window if you changed its
startup configuration, then the ERM user service. Use `erm check` to test
the grant. To allow interactive unlock, explicitly include `node_unlock`
in the operation list and use `erm node-unlock`. Replacing a grant replaces
that principal's entire operation list. Grant changes are read on the next
request. Removing the grant does not relock an already unlocked wallet.

The same Unix UID is a shared security boundary. A process running under it
may read private files and change user-writable grants. A scoped bridge
limits what its endpoints expose, but cannot defend against every process
with that UID. Use a separate Damage service account and protected key
storage when desktop compromise must not expose signing authority.

No root helper, sudo rule, shared cookie, automatic unlock or new wallet
permission is installed. Keep administrative operations separate. A
privileged system helper, if needed, should authorize each narrowly defined
action through a mechanism such as polkit and validate its arguments.

## Supervisor and failure behavior

`erm_work_sup` runs under the desktop's `erm_sup`. The registry monitor
discovers trusted paths and groups linked checkouts by their common Git
directory. Each repository supervisor owns a lease process, a permanent
poller and at most one temporary verification child. A poller crash leaves
the active job running. Loss of the lease tears down that repository's
subtree. The next holder checks the durable queue under the verification
lock and starts a fresh attempt for any interrupted candidate.

The normal userspace desktop enables verification by default. A legacy VM
already hosting Damage requires explicit `work_verification.enabled` opt-in.
Root, mismatched Linux user IDs, the pre-login greeter and the session host
are excluded. Use `#{enabled => false}` to disable the supervisor on boot.

Only trusted repositories are eligible. Offline compile and EUnit keep
their existing Bubblewrap sandbox, disposable source tree and resource
limits. The cheaper `check` profile performs a structural check only.
Acceptance, merge and deployment remain explicit operations.
