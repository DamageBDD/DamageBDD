# ERM command-line entrypoints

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

| Command | Effect |
| --- | --- |
| `erm apps` | List the packaged app catalog, even with the service stopped |
| `erm appearance` / `erm open appearance` | Open [Theme & Appearance](erm_appearance.md) to customise ERM apps |
| `erm lens` / `erm open lens` | Reveal or launch the Lens feed |
| `erm chat` | Open ECAI conversations |
| `erm dj` | Open ECDJ controls |
| `erm games` / `erm open games` | Open the native game library and launch settings |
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

Only one console attachment is allowed; detach an existing tmux console with
Ctrl-D before attaching elsewhere. Ctrl-D leaves the VM running; `q().` and
`halt().` stop it. No arbitrary MFA, expression, node name or cookie is accepted
by the command interface.

The wrapper uses bundled ERTS and the sanitized `desktop_clean.boot`, not a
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

## Focused validation

From the repository root with a development OTP on PATH:

```sh
escript apps/erm/test/run_cli_tests.escript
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
