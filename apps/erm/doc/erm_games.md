# ERM Games

Native GTK4 game library and launcher for the ERM user session. The interface uses
`gtkgs` and ERM's local `gtknode4` renderer. It opens with `erm games` or
`erm_games:show().` and discovers local installations in the background.

## What is included

- A dark, responsive card library with a selected-game panel, debounced live
  search, All / Installed / Favorites filters, title / recent sorting, and
  twelve-card pages. GTK FlowBox changes the number of columns with the window.
- Twenty curated profiles, plus imported titles outside the curated catalogue.
- Direct native launches, Steam, Heroic, Legendary, Lutris, UMU/Proton and Wine.
- Per-game executable, arguments, working directory, compatibility prefix,
  runner, store ID, environment and discovered-installation selection.
- Local favourites, custom entries and last-launch timestamps. Closing the
  window leaves the service and launched processes running.
- Distinct states for setup needed, ready, launching, tracked process running,
  store handoff requested and launch failure.

This is a launcher for existing installations. Downloads, purchases, account
login, updates and store-managed compatibility settings remain with the selected
game client. A successful launch request is not evidence of multiplayer or
anti-cheat compatibility.

## Apply and build

This rebased patch targets the `latest-erm.tar.gz` attached on 14 December 2026
(SHA-256 `0da1bc811b7cec062283a607e5bc51bf9b753eb870fba250782ca5d20b863900`).
It preserves the newer GTK accessibility and orbit/visualizer code. It is a
complete replacement for the original game launcher patch. Apply it at the
**DamageBDD repository root**, where `apps/erm` exists:

```sh
git apply --check ~/Downloads/erm-games-launcher-rebased.patch
git apply ~/Downloads/erm-games-launcher-rebased.patch
```

The new GTK FlowBox protocol requires rebuilding the native renderer as well as
the Erlang modules. For your Arch standalone build, use the existing packaging
entrypoint from the full repository:

```sh
apps/erm/packaging/userspace/build.sh pkg --target arch
```

Install the resulting package through your usual Arch package workflow, then:

```sh
systemctl --user restart erm-user.service
erm games
```

Building alone does not replace the installed release. The `apps/erm` source
archive does not contain the umbrella's full dependencies or `apps/erm_user`;
build in your full checkout. For an existing development runtime, rebuild with
the same profile that normally supplies ERM. A manual native rebuild is:

```sh
make -C apps/erm/c_src/gtknode4
```

Restart its GTK runtime after rebuilding. Hot-loading the Erlang UI into an old
native node cannot add the missing `flow_box` capability.

The zip contains the patch and the changed/new source files for review. Prefer
the checked patch over copying entire replacement files into a checkout with
uncommitted changes.

An optional desktop menu entry is included:

```sh
install -Dm644 apps/erm/priv/applications/erm-games.desktop \
  ~/.local/share/applications/erm-games.desktop
```

It invokes the already installed `erm` command. The existing legacy ERM app
launcher also has a Games entry; the game window itself always uses GTK4.

## First launch

Open `erm games`. The first scan checks Steam libraries, Heroic and Legendary
metadata, and known standalone paths under `~/Games`. Scanning does not execute
store clients, authenticate or make network requests.

Use **Launch settings** on a selected title to choose a detected installation or
configure it manually. Selecting an explicit launch profile preserves that
choice on subsequent scans. Without an override, ERM chooses the first usable
detected method, preferring BeamNG's directly executable Linux build when found.

Use **Add game** for a title outside the catalogue. Fields accept absolute paths
or paths beginning with `~/`. Arguments are a JSON list of strings:

```json
["-windowed", "an argument with spaces"]
```

Environment overrides are a JSON object:

```json
{"MANGOHUD": "1"}
```

ERM passes paths and argument arrays directly to `open_port`'s
`spawn_executable`. It does not expand shell expressions, substitute variables
or interpret pipelines in the arguments. To invoke a custom wrapper, select an
existing executable script as the executable.

The Installed filter is based on actual installation discovery or an existing
direct executable. Merely having Steam installed and manually entering an app
ID does not mark that game installed.

## Included profiles

| Game | Main configured routes |
| --- | --- |
| BeamNG.drive | Native Linux preferred when detected; Steam; configurable UMU/Wine |
| Insurgency: Sandstorm | Steam; imported Epic through Heroic/Legendary; configured Lutris |
| Counter-Strike 2 | Steam |
| Dota 2 | Steam |
| Team Fortress 2 | Steam |
| Cyberpunk 2077 | Steam; imported Heroic/GOG/Epic; configured UMU/Wine |
| Baldur's Gate 3 | Steam; imported Heroic/GOG; configured UMU/Wine |
| Elden Ring | Steam's configured runtime and normal online launch path |
| No Man's Sky | Steam; imported Heroic/GOG |
| Stardew Valley | Steam; imported Heroic/GOG; custom native executable |
| Terraria | Steam; imported Heroic/GOG; custom native executable |
| Factorio | Standalone Linux auto-detection; Steam |
| Hades | Steam; imported Epic/Heroic |
| Valheim | Steam |
| The Witcher 3: Wild Hunt | Steam; imported Heroic/GOG; configured UMU/Wine |
| Rocket League | Imported Epic/Heroic/Legendary; existing Steam ownership |
| Minecraft: Java Edition | Configure an installed official launcher or Prism command |
| Hollow Knight | Steam; imported Heroic/GOG; custom native executable |
| RimWorld | Steam; custom native executable |
| HELLDIVERS 2 | Steam's configured runtime and online services |

These are catalogue entries and launcher integrations. The implementation tests
do not run these commercial games. Other titles in valid Steam, Epic or GOG
installation records appear as imported library entries with their real IDs.

## BeamNG without the Steam client

When this executable exists and has execute permission:

```text
<installation>/BinLinux/BeamNG.drive.x64
```

the native profile uses the installation root as its working directory and
passes `-nosteam`. Both the native executable path and the launch option are
documented by BeamNG's own sources. This route also works when the installation
was discovered inside a Steam library; ERM runs the detected native executable.
Linux support and game-version-specific graphics behaviour remain upstream
concerns.

Manual configuration from the ERM console:

```erlang
erm_games:configure(<<"beamng">>, #{
    backend => native,
    executable => "~/Games/BeamNG.drive/BinLinux/BeamNG.drive.x64",
    cwd => "~/Games/BeamNG.drive",
    args => ["-nosteam"]
}).
erm_games:launch(<<"beamng">>).
```

## Sandstorm and store clients

An installed Steam copy uses app ID `581320`. Steam remains required for that
route, including its normal authentication and compatibility setup. An installed
Epic copy can be discovered from Heroic or Legendary's metadata. ERM uses the
actual Epic AppName from that installation; it does not invent a catalogue ID.

Heroic handoff uses the current URI form:

```text
heroic://launch?appName=<encoded actual AppName>&runner=legendary
```

Epic/Heroic protected multiplayer for Sandstorm was not validated here. A correct
launcher command does not establish that its current anti-cheat combination
works. Keep game arguments and compatibility settings for Heroic and Lutris in
those clients. A Lutris ID is its **local numeric game ID**, not a Steam app ID.

Native and Flatpak store installations retain their source identity. A Flatpak
profile uses `flatpak run <application-id> ...`; editing the profile preserves
its Flatpak app ID. Change that field explicitly when moving to a native client.

## UMU, Wine and Minecraft

For a Windows executable, choose UMU / Proton or Wine. Each game defaults to a
separate prefix under the ERM Games data directory. UMU defaults to
`PROTONPATH=GE-Proton`; a configured absolute Proton directory pins that runtime.
Its first launch may download a runtime. ERM does not run a Proton script
directly or require Steam for the UMU route.

The optional UMU database ID is left unset by default. Only enter an actual UMU
database ID; an arbitrary game slug does not establish that a matching protonfix
exists. Store login and game-specific launch requirements still apply.

Minecraft can use an already configured Prism instance through the native
command option:

```erlang
erm_games:configure(<<"minecraft">>, #{
    backend => native,
    executable => "prismlauncher",
    args => ["--launch", "MyInstance"]
}).
```

The instance ID is the instance folder name. Prism handles Microsoft
authentication, Java, mods and instance management. When a native entry points
to a launcher, ERM tracks that selected process, not every game child it may
spawn or hand off elsewhere.

## Configuration and persistence

The service starts on demand. It does not add game startup to the login greeter
or create a remote HTTP command-execution route. Existing `erm games` CLI
authorization and the user-session checks apply.

Optional application settings in your existing ERM user configuration:

```erlang
{games, #{
    enabled => true,
    game_dirs => ["~/Games", "/mnt/games"],
    runner_paths => #{
        umu => "/usr/bin/umu-run",
        heroic => "/usr/bin/heroic"
    }
}}
```

Merge that tuple into the existing `erm` application settings; do not replace
the rest of your user configuration. Default scanning works without it.
`runner_paths` supplies explicit executables during discovery. Per-game runner
fields take precedence in a saved launch profile. Optional discovery overrides
include `steam_roots`, `heroic_roots`, `legendary_roots` and `config_home`; these
replace the corresponding default root list. Empty root lists disable that
source. Legendary profiles discovered in a custom root retain
`LEGENDARY_CONFIG_PATH` so the runner uses the matching metadata and account.
Custom Heroic roots must correspond to the running client's active configuration;
ERM does not invent a separate Heroic profile-switch command.

Persistent state defaults to:

```text
$XDG_CONFIG_HOME/erm/games.json
```

When `XDG_CONFIG_HOME` is unset, the path is `~/.config/erm/games.json`. The game
prefix root defaults to `$XDG_DATA_HOME/erm/games/prefixes`, or
`~/.local/share/erm/games/prefixes`. `config_path` and `data_dir` can override
these locations.

The versioned JSON file holds explicit profiles, favourites and last-launch
timestamps. Saves use a private mode-0600 temporary file, sync and atomic
rename. Malformed existing preferences are reported and never silently
overwritten. Fix or move aside that file yourself, then restart the game service
to reload it. Do not edit the file concurrently with the running service.

At most 512 explicit profiles and 32 live launcher workers are retained.
Discovery bounds metadata size, parser depth, root count, manifest count and
warning count. The UI renders twelve cards at a time rather than thousands of
native widgets.

## Process state and diagnostics

`Running` means ERM has an active direct native, Wine or UMU process. It does not
mean a gameplay session has been independently observed. `Launch requested`
means ERM invoked a store client or dispatcher. The client may return
immediately or stay open after the game exits; neither event is treated as a
measured gameplay duration.

Repeated clicks are suppressed while starting a direct process. Store handoffs
have an eight-second duplicate-click guard, after which another request is
allowed even if the client process remains open. A late response from an older
dispatcher cannot overwrite a later launch's state.

Closing the game library does not stop the game service. Stopping or restarting
the entire ERM runtime closes its managed ports; the precise effect on a game
depends on its process/launcher behaviour. This version deliberately has no
misleading force-stop button for games owned by an external launcher.

Useful local Erlang calls:

```erlang
erm_games:snapshot().                 % Library, availability and scan status
erm_games:refresh().                  % Start a background rescan
erm_games:plan(<<"beamng">>).          % Inspect the executable/argv before launch
erm_games:favorite(<<"beamng">>, true).
erm_games:log(<<"beamng">>).           % Last completed process output, up to 32 KiB
erm_games_ui:close().                 % Close just the library window
```

Logs are bounded in memory and are not saved as permanent files. Exit errors,
missing runner paths and unavailable executables remain visible through the
snapshot and UI. The service does not attempt account login or auto-install
missing runtimes, other than what the explicitly selected upstream launcher
itself does on launch.

## Validation

Run the focused backend suite from a built full checkout:

```sh
escript apps/erm/test/run_games_tests.escript
escript apps/erm/test/run_cli_tests.escript
```

The first command finds the repository's existing JSX dependency. If your build
keeps dependencies elsewhere, set `ERM_GAMES_JSX_EBIN` to that dependency's
compiled `ebin` directory. The tests use temporary directories, realistic store
metadata fixtures and harmless local executables; they do not require installed
commercial games. It also exercises the actual library service with the fake
GTK backend to validate search, settings preservation, provider switching and
window/process lifecycle without needing a display.

The delivered validation notes record the exact checks run for this patch,
including native GTK compilation, UI behaviour and rendering where available.
Full commercial-game playback, online multiplayer and GPU performance require
your installed game copies and hardware.

## Primary interface references

- [BeamNG launch arguments](https://docs.beamng.com/modding/programming/launch_arguments/)
- [BeamNGpy executable discovery](https://github.com/BeamNG/BeamNGpy/blob/master/src/beamngpy/beamng/beamng.py)
- [UMU official command manual](https://github.com/Open-Wine-Components/umu-launcher/blob/main/docs/umu.1.scd)
- [Heroic shortcut URI implementation](https://github.com/Heroic-Games-Launcher/HeroicGamesLauncher/blob/main/src/backend/shortcuts/shortcuts/shortcuts.ts)
- [Legendary command documentation](https://github.com/legendary-gl/legendary/blob/master/README.md)
- [Lutris launch command handling](https://github.com/lutris/lutris/blob/master/lutris/gui/application.py)
- [Prism Launcher command line](https://prismlauncher.org/wiki/getting-started/command-line-interface/)
- [Valve's Proton and anti-cheat guidance](https://partner.steamgames.com/doc/steamhardware/proton)

Interface research date: 14 December 2026. Upstream compatibility can change;
the catalogue's notes describe routes and limitations, not certifications.
