# damage_pkg for Arch

This OTP application starts with Damage. It is idle until a local caller or a
node administrator requests a scan. It never installs packages, refreshes
mirrors, invokes sudo, mints tokens or publishes your inventory. The full
umbrella must include ecai on the code path. Since ecai itself starts after
damage, the package index loads its pure relation modules only on demand.

## Run

From the repo root, run `apps/damage_pkg/test/arch_smoke.sh` with Erlang,
EUnit, Python 3, pacman, pacman-conf and tar installed. The script compiles the relevant modules and
uses an isolated temporary libalpm database. Its unsigned test repository has
no servers and exists only in the fixture. No host packages are changed.

Build the umbrella normally with `rebar3 compile` and restart the release.
In the running Damage Erlang shell, try the following.

```erlang
{ok, Summary} = damage_pkg:sync().
damage_pkg:status().
damage_pkg:package(<<"pacman">>).
damage_pkg:relations(<<"pacman">>).
damage_pkg:dependents(<<"openssl">>).
damage_pkg:updates().
damage_pkg:affected().
damage_pkg:verify(maps:get(snapshot, Summary), database).
damage_pkg:verify({files, <<"pacman">>}).
```

For periodic scans add this application entry to the sys.config list and
restart. The interval is in seconds (30 through 86400, otherwise disabled).

```erlang
{damage_pkg, [{sync_interval_seconds, 300}, {dbpath, "/var/lib/pacman"}]}
```

Match dbpath to the node's pacman configuration. Scans use /usr/bin/pacman
with the selected DB path, the system config and C locale. A scan reads
installed versions twice around the local desc files and the -Qu query.
It rejects lock files, mismatched inventories and query errors. Each command
has a 30 second output deadline and an 8 MiB capture limit. Calls are serial.
Failures invalidate the previous result until a successful refresh.

## Upstream and ECAI

Upgrade candidates reflect the node's **cached sync databases**. The scan
time says when Damage read them, not when the mirrors last changed. Keep
using your normal full Arch upgrade workflow. This does not fetch upstream
metadata, track AUR releases or predict transaction replacements. The
no-upgrades assertion only checks pacman's cached -Qu result.

The in-memory index uses ecai_relation triples for required dependencies and
provided capabilities. Inspect the spec metadata for version constraints.
The index is reused when installed metadata is unchanged. Reverse traversal
includes every potential provider, can overestimate impact, handles cycles
and includes the changed roots. Optional dependencies are excluded.
The snapshot ID hashes parsed inventory, updates and ERM holds. It excludes installed bytes.
Restarting clears the snapshot. No package inventory goes to the learner.

## Damage verification

Run priv/features/arch.feature from this application through the normal
Damage runner as a configured node_admin. Only the compact summary is added
to the scenario context. Dry runs check permissions and cost without scanning.
To require an empty upgrade list, append this optional assertion.

```gherkin
    And there are no pending Arch upgrades
```

Installation and direct dependency assertions read the selected snapshot.
A changed snapshot requires a new Given. File presence (-Qk) and installed
database consistency (-Dk) are live checks, so run them outside upgrades.
These checks do not authenticate package bytes or exercise application
behaviour. Add workload-specific steps to the same feature where needed.

## Dashboard and ERM

In Damage, open **Node administration → Packages** (`/#node-packages-tab`).
Press **Refresh inventory** for the first scan. Search or filter installed
packages and click the graph to follow direct dependencies or reverse links.
The **Affected** set includes pending upgrades and their transitive users.
Version arrows come from the local sync cache and include pacman flags.
The amber version is a candidate from the local cache. Changes require local approval.

In a running ERM desktop, run `erm packages` or `erm_pkg_ui:show().` in its
Erlang shell. The GTKGS window scans on first use, starts on Pending if
updates exist, and keeps the interface responsive while pacman runs. Select
Installed to search every package. Both interfaces use `damage_pkg_view`.

An ERM instance running inside Damage shares its snapshot and verification
history with the dashboard. The standalone userspace release loads the package
code and two ECAI graph modules without booting Damage or ECAI. It runs its own
unprivileged scan and keeps its own results. Rebuild that release with
`apps/erm/packaging/userspace/build.sh release` from the full umbrella.
An operator with an **already connected** trusted Erlang peer can optionally
set `pkg_damage_node` in the `erm` application to that node atom before opening
the window. A disconnected target is reported without falling back locally.
The stock standalone service keeps its isolated distribution settings.

**Check database** runs pacman -Dk. **Check files** runs pacman -Qk on the
selected installed package. The latest attempt and time for each check appear
in the UI, including checks run through Damage steps on the same worker.
A failed attempt can indicate either a detected problem or a pacman error.
The result describes that check at the time shown, not a signature, content
hash, vulnerability assessment or general system health verdict. A refresh
retains checks for identical metadata. A new snapshot, failed scan or restart
clears the results. Changes to files alone require another file check.

## Set up local package management

Build and restart Damage with the amended application. Rebuild and reinstall
the standalone ERM release if you use it. On the Arch desktop, install the
helpers from the same trusted checkout as your desktop user. The setup tool
uses sudo for system files. It needs Python 3, make, a C compiler, pkgconf,
libassuan, libgpg-error, pinentry with a working GTK or Qt backend, sudo,
xdg-utils, GLib tools and a desktop terminal. GPG integration requires GnuPG.

```sh
apps/erm/packaging/package-actions/setup --holds --gpg
```

The base install places `erm-pkg` in `/usr/local/bin` and `erm-pinentry`,
`erm-askpass` and `erm-pkg-hold` in `/usr/local/libexec`. It registers
`erm-pkg-review.desktop` for `erm-pkg://` links for the current user.
Run without either option to leave pacman and the GPG agent configuration
alone. For a file-only preview use `setup --stage "$PWD/stage"` instead.

- `--holds` adds an Include under [options] in `/etc/pacman.conf`. It saves
  the original as `/etc/pacman.conf.erm.bak` when adding the directive.
  Only the root helper edits `/etc/pacman.d/erm-holds.conf`. It checks the
  effective IgnorePkg set and rolls back a failed validation. Use the default
  Arch root and DBPath for managed holds. A pre-existing hold outside ERM
  stays in force after an ERM unhold. Holds can cause incompatible partial
  upgrades. Review them before upgrading.
- `--gpg` sets one pinentry-program in the current user's gpg-agent.conf,
  backs up an existing config as `gpg-agent.conf.erm.bak`, then reloads the
  agent. An existing backup is never overwritten. Keep your previous agent
  setting if you need a specialised frontend. See the
  [Pinentry notes](../erm/priv/pinentry/README.md) for tests and rollback.

The desktop login launcher exports SUDO_ASKPASS when the installed helper
exists and the variable is unset. Use `sudo -A` for GUI prompts. Ordinary
terminal sudo keeps its normal behaviour. The package reviewer sets its own
helper explicitly. No sudoers changes, setuid programs or password storage
in Damage are required. The sudo adapter handles one password prompt at a
time. Use the standard terminal workflow for customised MFA.

### Review a change

1. Open **Node administration → Packages** or `erm packages` and refresh.
   Use the repository search to install an exact named package. Select an
   installed package to reinstall its current version, uninstall it, or hold
   it. The held list can release entries for packages removed outside ERM.
2. Read the proposed changes and warnings. **Full upgrade** estimates the
   transaction against cached repositories. The final `pacman -Syu` refreshes
   databases and can produce a different list. Check pacman's final prompt.
   Installation uses `-S --needed`, reinstallation uses `-S` and uninstall
   uses `-R` for one name. Dependency checks and confirmation remain enabled.
3. Open local review within five minutes. For another node, copy the command
   into a graphical login terminal on that machine. If the desktop launcher
   inherits NoNewPrivileges, use an independent login terminal and keep the
   service hardening in place. The review checks the machine boot ID, package
   inventory, updates, holds and resolved targets again. The link is an
   untrusted draft. It grants no authority and can be replayed while valid.
4. Check the local command. Type the displayed action and package name to
   proceed, or press Enter to cancel. Authenticate only in a local prompt.
   Cancelling a preview in the UI cannot stop a transaction already opened
   separately. After completion, refresh and run the database and file checks.

Search and plans require working system pacman configuration. Match the
application's dbpath to `pacman-conf DBPath`. There are no AUR builds,
recursive removals, forced upgrades or remote writes. To disable managed
holds, unhold all ERM entries first, remove the exact ERM Include from
pacman.conf, check `pacman-conf`, then remove the empty managed file.
Restore the previous GPG directive and reload the agent before uninstalling
the frontend.

### Removing a protected package

Pacman's IgnorePkg excludes a package from upgrades. HoldPkg requests a
separate confirmation for removal. An ERM-managed hold must still be
released in ERM first. A separate HoldPkg rule stays in force.

If pacman stops its read-only preview at the HoldPkg question, ERM checks
the rule and the exact installed version before displaying a conditional
preview. An unexpected reply or dependency error still stops the preview.
The final local pacman command asks for confirmation interactively.
Decline the question to keep the package.

### Diagnosing a failed preview

Run this in the checkout on the selected Arch host as the desktop user.
The command reads the local databases and prints a preview or the failing
step. It never approves a transaction, generates a ticket or invokes sudo.

```sh
python3 -I apps/damage_pkg/priv/erm-pkg diagnose remove flameshot
LC_ALL=C pacman -Rp --print-format '%n %v' -- flameshot </dev/null
```

After rebuilding and deploying ERM, follow its file log and retry Uninstall.
If the path is overridden, run `erm_log:log_file().` in the ERM shell.

```sh
tail -F "${XDG_STATE_HOME:-$HOME/.local/state}/erm/erm.log" | grep --line-buffered damage_pkg
```

For a remote package backend, inspect the OTP log on the selected host.
A local diagnostic cannot reproduce a different service environment or a
stale UI snapshot. The bundled planner lives in the damage_pkg application
priv directory. The desktop copy in /usr/local/bin is separate.

### Node-admin HTTP endpoints

All endpoints under `/api/node_admin/packages` require a node administrator.
POST requests use JSON and the header `X-Damage-Packages: 1`.

| Request | Input | Result |
| --- | --- | --- |
| GET | none | Inventory, counts and last checks |
| GET /detail | Query parameters snapshot and name | One package, dependency specs, providers and dependents |
| GET /search | Query parameters snapshot and q (2–80 characters) | Up to 50 cached matches, exact name first |
| POST /plan | `{"snapshot":"…","action":"install","name":"tree"}` | Targets, warnings, expiry and a local review ticket |
| POST /sync | `{}` | Rescan and return the inventory |
| POST /verify | `{"snapshot":"…","check":"database"}` or `{"snapshot":"…","check":"files","name":"pacman"}` | Updated inventory including the check outcome |

Check the returned status fields even on HTTP 200. Stale snapshot requests
return HTTP 409. Refresh before retrying. Valid actions are install, reinstall,
remove, hold, unhold and upgrade. Use an empty name for a full upgrade.
No route accepts commands, paths, passwords or approval of a transaction.

### Tests

From the project root, the following commands use local fixtures. The browser
test requires Python Playwright and Chromium.

```sh
apps/damage_pkg/test/arch_smoke.sh
python3 apps/damage_pkg/test/test_holds.py
python3 apps/damage_pkg/test/test_review.py
python3 apps/erm/packaging/package-actions/test_setup.py
make -C apps/erm/priv/pinentry test
apps/erm/test/pkg_isolated/run.sh
escript apps/erm/test/run_cli_tests.escript
python3 apps/damage/test/scripts/node_packages_browser_test.py
python3 apps/erm/packaging/userspace/test_lens_verifier_release.py
```
