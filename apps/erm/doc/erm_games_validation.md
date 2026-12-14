# ERM Games — implementation and validation

Date: 14 December 2026.

## Delivery baseline

Rebased onto the user's attached `latest-erm.tar.gz` from 14 December 2026,
SHA-256 `0da1bc811b7cec062283a607e5bc51bf9b753eb870fba250782ca5d20b863900`.
The supplied patch uses paths below `apps/erm` and is intended to be applied at
the full DamageBDD repository root. No live user machine, production service,
external repository or game store account was changed.

The original patch's context conflicted with two newer C renderer blocks:
accessibility/orbit option application and the orbit-aware box constructor.
Both were preserved while inserting live entry change handling and FlowBox
creation at their new locations. The six game modules are byte-identical to the
original implementation. The orbit, scenes and chat headers, native Makefile
and `chat_ui = 2` handshake remain intact.

## Result

The implementation adds six production modules:

| Module | Responsibility |
| --- | --- |
| `erm_games` | On-demand user service, asynchronous scans, profiles, favourites and process state |
| `erm_games_catalog` | Twenty popular-game profiles and matching by store ID/title |
| `erm_games_discovery` | Bounded read-only Steam, Heroic, GOG, Epic and standalone install discovery |
| `erm_games_runner` | Validated executable/argv/env plans and bounded process-output workers |
| `erm_games_store` | Versioned JSON preferences and atomic private writes |
| `erm_games_ui` | Responsive GTK4 library, search, filters, settings and launch log windows |

Shared GTK support adds negotiated FlowBox containers and opt-in live entry
change notifications. The fixed CLI app catalogue and existing legacy launcher
now expose Games. The optional desktop entry invokes `erm games`.

## Automated checks

Both suites below were rerun successfully against the rebased source. All
delivered Erlang modules and focused tests compile with warnings treated as
errors in the test runner. Validation used Erlang/OTP 25; the source avoids
version-specific newer syntax. The user's actual OTP 29 production release was
not built in this isolated app-source workspace.

### Game launcher suite: 33 tests passed

Command:

```sh
escript apps/erm/test/run_games_tests.escript
```

The workspace used `ERM_GAMES_JSX_EBIN` to locate the already available real JSX
dependency. Full repository builds normally supply it in `_build/*/lib/jsx/ebin`.

| Area | Passing tests | Covered behaviour |
| --- | ---: | --- |
| Catalogue and discovery | 11 | VDF parsing/escaping/bounds, custom Steam libraries, partial/stale installs, executable permissions, native preference, Epic app IDs, GOG cached titles, unknown games, Flatpak provenance and custom Legendary config |
| Launch runner | 8 | Literal argv and paths, actual process output, numeric Steam IDs, encoded Heroic URIs, UMU prefixes, absence of invented UMU IDs, invalid input rejection, no atom growth, actionable path errors and Flatpak argument arrays |
| Preferences | 5 | Unicode/argv round-trip, mode 0600, atomic temporary-file cleanup, corruption/version handling, duplicate IDs, size bounds including the final newline and missing-file defaults |
| Service | 6 | Running/exit state, duplicate-launch prevention, persistent favourites/last launch, dispatcher state, failure/retry, missing installs, corrupted preferences and stale-dispatcher event isolation |
| GTK UI | 3 | Search/filter/order, JSON data parsing, a full service/UI lifecycle with backend switching, Flatpak round-trip, Steam ID prefill, draft preservation, stable card widgets and UI closure while a real harmless process keeps running |

### Existing CLI regressions: 37 tests passed

Command:

```sh
escript apps/erm/test/run_cli_tests.escript
```

The catalogue expectation and dispatch coverage include Games. Existing
session gating, disabled-runtime checks, fixed-name validation, frame bounds,
reader limits, timeouts and shutdown tests passed.

The host denies Unix-domain socket creation. The existing suite explicitly
reported its AF_UNIX integration check as skipped; loopback protocol/framing
tests passed. That skip is a host limitation, not a verified Unix-socket result.

## Original native GTK build and real interaction test

The real interaction results in this section were obtained for the original
launcher delivery before this source-context rebase. They are retained as
historical validation, not a claim that the newer orbit renderer was exercised
in that run. The rebase's fresh native compile result is recorded in the separate
rebase report shipped with the replacement patch.

The changed C renderer compiled against GTK 4.18.6 with the available Erlang EI
library. Compilation emitted only existing GTK/X11 deprecation warnings.
Dependencies were extracted into a temporary validation directory; no system
packages were installed or replaced.

The actual GTK window ran under cookie-authenticated TCP Xvfb with software
rendering and the real game service. `G_DEBUG=fatal-criticals` was enabled.
The final source was rerun after the last UI adjustments.

Confirmed window geometries and visual inspection:

| Window | Geometry | Observation |
| --- | --- | --- |
| Library, wide | 1280 × 820 | Five card columns, clear selected-game panel and controls |
| Library, narrow | 700 × 820 | Cards reflowed without horizontal clipping |
| Library, minimum | 560 × 820 | Two card columns; selected-game actions wrapped |
| Launch settings | 720 × 820 | Scrollable form and action controls remained accessible |

Real XTest keyboard input exercised live search, selection, compatibility notes,
favourite persistence and filtering, opening the settings editor, saving a custom
entry, pressing Play, deleting the custom entry, and closing/reopening the UI.

The custom entry was explicitly named **Launch smoke test** and invoked
`/bin/true`. Completion required both a positive recorded last-launch timestamp
and `session.exit_code = 0`, ruling out an early assertion against the initial
Ready state. It was removed after the check.

The native renderer retained the same OS process ID and reported **zero
restarts**. No GTK critical occurred. The native endpoint does not implement
`gtkgs:inject`; the real interaction test therefore used XTest rather than
claiming the fake-backend injection API tested native keyboard events.

## Patch and packaging checks

`git diff --check` passes. The patch is checked and applied to a fresh extraction
of the source snapshot. Every patched/new file is compared byte for byte with
the delivered implementation. The archive contains the patch, changed/new source
files, documentation and validation notes; it excludes dependency downloads,
compiled runtime artifacts, credentials, game files and QA screenshots.

## Practical limits

- Commercial games were not installed or played. No online multiplayer,
  publisher authentication or anti-cheat path was certified.
- Full DamageBDD/ERM package building requires the complete repository and
  its existing `apps/erm_user` and dependency graph. Only the supplied ERM app
  snapshot was available here; no installable Arch package is claimed.
- Steam/Heroic/Legendary/Lutris dispatchers can outlive or return before their
  game. Their UI status is a launch request, not a measured gameplay duration.
- Native, Wine and UMU states track the invoked process. A custom native
  launcher which hands off to another process can have a different lifetime
  from the eventual game.
- Game libraries, compatibility runtime selection and accounts remain local
  to the configured client. Custom Heroic metadata roots must match that
  client's active configuration.
- GPU performance, controller navigation, HiDPI tuning and the target Arch
  desktop environment require validation on the user's hardware. The UI is
  keyboard-operable using standard GTK controls; no gamepad-specific mode is
  claimed.

## Upstream interfaces

The implementation uses BeamNG's documented `-nosteam` flag, UMU's documented
`WINEPREFIX`/`PROTONPATH` invocation, Heroic's current query-style launch URI,
Legendary's launch command and configuration-root environment variable, and
Lutris's local numeric game URI. Primary links and practical setup examples are
included in `erm_games.md`.
