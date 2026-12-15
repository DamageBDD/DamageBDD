# Automatic source reload in the ERM user node

The existing Damage implementation already provided source compilation,
filesystem events, content-hash reconciliation, debouncing, staged Rebar builds,
and atomic BEAM publication. The separate ERM user node did not start that
coordinator: its lifecycle API was tied to `damage_sup`. Also, setup required
`fs` even though the coordinator already implemented polling reconciliation.

This update reuses that implementation under `erm_sup`, via `erm_dev_reload`.
The separate ERM node does not start the Damage application or communicate with
the main Damage node. Enabling source reload is explicit and disabled by default.

## Install once

The patch targets the uploaded Damage snapshot and the latest attached ERM
snapshot. `dev-reload-baseline.json` records their SHA-256 values. It is independent
of the preceding DJ standalone-ranking patch and does not replace that fix.

From the parent DamageBDD repository:

```sh
git apply --check ~/Downloads/erm-automatic-source-reload.patch
git apply ~/Downloads/erm-automatic-source-reload.patch
rebar3 compile
```

For an installed standalone release, rebuild/install the normal ERM user
package once and restart the user service. The ERM app now declares `compiler`
so the release dependency closure includes the compiler required by source mode.
No JavaScript package, source-watcher executable, or new runtime dependency
outside the existing OTP/Damage stack is added.

For an already-running development user node with the OTP compiler available,
load the rebuilt implementation once in `erm shell`:

```erlang
Repo = "/home/steven/DamageInc/DamageBDD".
true = code:add_patha(filename:join(Repo,"_build/default/lib/damage/ebin")).
true = code:add_patha(filename:join(Repo,"_build/default/lib/erm/ebin")).
Bootstrap = [damage_reload_config,damage_reload_build,damage_reload,
             erm_dev_reload,erm_optional_services].
case [M || M <- Bootstrap, not code:soft_purge(M)] of
    [] -> code:atomic_load(Bootstrap);
    Busy -> {error,{old_code_still_in_use,Busy}}
end.
```

The result must be `ok`. Do this in the authenticated ERM user VM, not the
Damage development shell, greeter or persistent session host. An installed
release without the compiler application needs the rebuilt package rather than
only these development BEAMs. Reloading the optional bootstrap module does not
itself enable source watching.

## Enable automatic source compilation

In the ERM user shell:

```erlang
erm_dev_reload:start(
    "/home/steven/DamageInc/DamageBDD",
    [{modules,[erm_dj,erm_dj_session,erm_dj_match]},
     {watcher,poll}]).
```

After `{ok,Pid}`, edits to `.erl` or `.hrl` files under the configured source and
include roots trigger recompilation of that exact module batch and atomic
publication. Source mode compiles to in-memory BEAM binaries; no manual
`rebar3 compile` is required for subsequent ordinary edits. It does not overwrite
installed release files or write `.beam` files into the source directory.

Add any other modules you intend to develop to the explicit `modules` list.
For example, include `erm_dj_policy`, `erm_dj_ranker` and `erm_dj_engine` if the
preceding DJ patch is applied and you intend to edit those modules too. A
missing allowed source rejects the whole candidate batch, preserving live code.

The module list is mandatory in source mode. The wrapper defaults to:

- `mode = sources`, `apps = [erm]`.
- Source roots at `Repo/apps/<app>/src`.
- Existing `Repo/apps/<app>/include` directories and `Repo/include`.
- `load_on_start = true` (compile the current sources immediately).
- `rescan_ms = 1000`, `debounce_ms = 300`, `retry_ms = 1000`.
- `watcher = auto`: filesystem events when `fs` is available, hash polling when
  unavailable; reconciliation runs in either case.

Use `{watcher,poll}` for a dependency-free polling backend. It also supports
watch-root characters that the existing `fs` command backend cannot quote.
Source/include roots can be overridden using explicit absolute paths.

Configuration is a proplist, consistent with the existing Damage reload config.
`start/2` validates before replacing a running ERM coordinator. Its configuration
is saved in this VM's application environment so optional reconciliation does
not immediately disable a manually started watcher.

## Inspect and control

```erlang
erm_dev_reload:status().
erm_dev_reload:pause().
erm_dev_reload:resume().
erm_dev_reload:reload().
erm_dev_reload:stop().
```

`status/0` reports `owner => erm_sup`, configured paths/modules, polling or event
selection, whether compilation is active, deferred modules and `last_result`.
A successful batch reports `{loaded,[Module,...]}`. `reload/0` queues a forced
recompile; it returns `{ok,queued}` before compilation finishes.

Pause prevents publication; resume schedules recompilation. Stop removes only
the ERM-owned coordinator and disables its configuration in this VM. It does
not revert previously loaded code. A normal release restart returns to installed
code. Stop does not edit a saved user configuration file.

There is one shared coordinator name per VM. The ERM facade refuses to adopt,
stop or reconfigure a coordinator owned by `damage_sup`. Legacy Damage
`damage_reload:start/0`, `stop/0` and `reconfigure/0` continue using their original
supervisor and configuration. Both nodes remain independent.

## Enable at user-session startup

Merge this into the existing `erm` application entry in the ERM user's config:

```erlang
{dev_reload,[
    {enabled,true},
    {root,"/home/steven/DamageInc/DamageBDD"},
    {mode,sources},
    {modules,[erm_dj,erm_dj_session,erm_dj_match]},
    {watcher,poll},
    {rescan_ms,1000}
]}
```

The existing optional-service bootstrap starts it after `erm_sup` is live,
without making desktop startup depend on a working compiler or source tree.
Invalid/unavailable tooling remains inspectable without starting Damage.
Use the existing config-file loading/restart workflow for the user service.
If changing only a live application setting, call
`erm_dev_reload:reconfigure/0` afterwards. Invalid replacement configuration
leaves the current reloader running. To disable across node restarts, set
`{enabled,false}` in the saved configuration too.

Greeter, session-host and the Damage development-shell context refuse this
facade. Supervisor, app-entry and reloader lifecycle modules are excluded from
automatic reload; their updates need a deliberate reload/restart procedure.

## Full Rebar mode

When changes need project hooks, generated files, parse transforms or dependency
builds, select the existing staged Rebar mode:

```erlang
erm_dev_reload:start(
    "/home/steven/DamageInc/DamageBDD",
    [{mode,rebar},{apps,[erm]},{watcher,poll},
     {build_timeout_ms,300000}]).
```

It runs the existing argv-based `erlexec` build in a private per-coordinator
`REBAR_BASE_DIR` and publishes changed permitted modules only after a successful
build. Root `rebar.config`, `rebar.config.script`, and `rebar.lock` are now
fingerprinted individually, including creation/deletion. Selected `.app.src`
files also trigger a build. The repository root is not recursively scanned.

Rebar mode requires the normal project toolchain and can be considerably slower.
Source mode instead reuses applicable loaded compile options and configured
include directories. `-include_lib` still follows the running VM's application
code paths; source mode does not replace installed dependencies or redirect
resource/NIF/native executable paths to the checkout.

## Publication limits

Compilation runs outside the coordinator's request loop. Source/header hashes
are checked before and after compilation and again before publication. A newer
edit supersedes a deferred candidate. Compiler errors retain the entire live
batch, and the next source fix is automatically retried.

Publication uses `code:prepare_loading/1` and `finish_loading/1`. Only soft purge
is attempted. Processes using an older generation remain alive; publication is
deferred and retried. No forced purge, application restart or UI reset occurs.

Candidates importing `load_nif`, declaring native functions, or using `on_load`
are rejected. Previously loaded native modules are also restart-required even
when a new plain BEAM attempts to replace them. VM NIF taints and digest-matched
current objects avoid confusing a newly written disk object with live code.

This is trusted-operator development tooling, not a source sandbox or general
OTP release upgrade. It does not migrate gen_server state or record layouts,
refresh startup-only configuration, swap native GTK/C-node binaries, or run
`code_change/3` automatically. Use a targeted process restart or release upgrade
when those representations change. Keep startup-protected modules and native
components out of automatic batches.

## Verification

Verified on OTP 27, compiling changed production modules with warnings as
errors. All 32 reload tests pass:

- 16 backend/config tests, including actual NIF-to-plain replacement rejection.
- 16 ERM integration tests using real edits/compilation/loading, missing `fs`,
  header edits, compile-error recovery, busy-code retry, optional boot, explicit
  session restrictions, supervisor ownership and legacy Damage lifecycle APIs.

Run the ERM integration suite:

```sh
apps/erm/test/dev_reload_isolated/run.sh
```

The integration runner creates a private VM and temporary source tree. It does
not start Damage, the real desktop, ECAI or filesystem watcher executables.
Native filesystem-event delivery, a full umbrella/Rebar build, packaging and a
live installed desktop were not exercised here; polling source edits were.
