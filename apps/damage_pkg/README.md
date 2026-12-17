# damage_pkg for Arch

This OTP application starts with Damage. It is idle until a local caller or a
node administrator requests a scan. It never installs packages, refreshes
mirrors, invokes sudo, mints tokens or publishes your inventory. The full
umbrella must include ecai on the code path. Since ecai itself starts after
damage, the package index loads its pure relation modules only on demand.

## Run

From the repo root, run `apps/damage_pkg/test/arch_smoke.sh` with Erlang,
EUnit, pacman and tar installed. The script compiles the relevant modules and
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
The snapshot ID hashes parsed inventory and updates, not installed bytes.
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
The amber version is an available candidate. Nothing here applies it.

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

### Node-admin HTTP endpoints

All endpoints under `/api/node_admin/packages` require a node administrator.
POST requests use JSON and the header `X-Damage-Packages: 1`.

| Request | Input | Result |
| --- | --- | --- |
| GET | none | Inventory, counts and last checks |
| GET /detail | Query parameters snapshot and name | One package, dependency specs, providers and dependents |
| POST /sync | `{}` | Rescan and return the inventory |
| POST /verify | `{"snapshot":"…","check":"database"}` or `{"snapshot":"…","check":"files","name":"pacman"}` | Updated inventory including the check outcome |

Check the returned status fields even on HTTP 200. Stale snapshot requests
return HTTP 409. Refresh before retrying. No route accepts commands, paths or
installation operations.

### Tests

From the project root, the following commands use local fixtures. The browser
test requires Python Playwright and Chromium.

```sh
apps/damage_pkg/test/arch_smoke.sh
apps/erm/test/pkg_isolated/run.sh
escript apps/erm/test/run_cli_tests.escript
python3 apps/damage/test/scripts/node_packages_browser_test.py
python3 apps/erm/packaging/userspace/test_lens_verifier_release.py
```
