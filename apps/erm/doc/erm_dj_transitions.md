# DJ track transitions and icon controls

This patch targets the ERM snapshot `latest-erm.tar(20261216-071926).gz`.
It includes the DJ transition repairs and Previous control. It extends the
existing Lens icon support while preserving its layout and keyboard shortcuts.
Use this patch by itself on that snapshot.

## What caused the transition failures

The listening player used the same catalog protection for a recording already
playing and a candidate still being prepared. That prevented eviction, but it
also prevented repair of a stale or corrupt cached next track. Preparation
returned `protected_cache_changed` even with ample quota available. The UI
collapsed this into the generic catalog preparation error shown in the report.
The screenshot alone does not identify which catalog error occurred on that
machine. A damaged cache entry reproduced this failure in testing.

The session also retained only its small prefetch window from a larger ranked
result. If those downloads failed, it discarded usable later candidates.
Separately, an exact-entry end-of-file event arriving during a voice or control
operation could be remembered without advancing once that operation finished.
A delayed default-playlist startup attempt could also race a DJ selection while
MPV was idle and waiting for a download.

## Repaired behavior

- The catalog separates **playback protection** from **preparation reservations**.
  Both protect admission space. A reservation permits repairing an obsolete
  cached copy before playback. The catalog protects desktop playback
  and active Subsonic streams against replacement. Protection is checked again before committing a
  repaired download. Preparation reservations are not restored after a restart.
- The session keeps a bounded metadata backlog independently of the configured
  download window. A failed preparation can advance to another ranked candidate
  while the current recording continues. Preparation remains serial, and the
  configured prefetch limit still bounds audio prepared ahead of playback.
- Failed candidate IDs are retained in a bounded list across an exhausted
  selection batch. A later explicit Next can try untried matches before
  repeating the same failed downloads. A small catalog can still retry when it
  has no fresh matches left.
- Next joins an in-progress head preparation. Repeated clicks do not cancel and
  restart the same download. The status shows the track being prepared or loaded.
- Remembered end-of-file events resume progression after another operation
  finishes, using the exact MPV entry identity. Manual pause and foreign playback
  retain their existing protections.
- Canceled MPV appends retain their identity and cache protection while their
  acknowledgement is in flight. A new selection waits asynchronously for that
  result. Unused successors are removed and confirmed absent before releasing
  their cache slots. If a successor has already started, the session recognizes
  its playback while preserving the user's pending navigation request.
- Default playlist autoplay defers while a DJ selection is active, including
  when its library scan finishes after the user starts a request.
- Download failures such as HTTP status, timeout, missing album track, size limit,
  cache conflict, and unfinished cleanup have specific messages. Raw failure
  details remain in session/catalog status.

These changes cannot make an unavailable source or Kubo daemon respond. Attempts
are bounded. If they fail, the player displays the source, disk, or playback error.

## Controls and Previous behavior

The listening layout uses GTK symbolic icons for Talk/Cancel, Previous,
Play/Pause, Next, request submission, automatic DJ, voice settings, and
visualization selection. Text remains in tooltips and explicit GTK accessible
labels/descriptions. Dynamic controls update their icon, action name, and hint
together. Buttons remain keyboard focusable.

Previous is visually smaller than Play and Next. It is enabled after a previous
track has actually played in this session. It replays that recording from the
start, revalidating catalog audio if necessary. History advances only after a
successful playback handoff. Next can then return to the recording you left and
continue the saved upcoming queue. History is bounded to 40 recordings and is
session-local, so a fresh ERM process starts without a Previous destination.

The GTK bridge uses Lens's existing `icon_name` handler and adds `icon_size`
and `accessible_description`. Update both the Erlang frontend and native binary.
The packaged listening layout and its built-in fallback share the same controls.

## Apply and build

Run these commands from the DamageBDD repository root after downloading the patch.

```sh
git apply --check ~/Downloads/erm-dj-transition-controls-rebased.patch &&
git apply ~/Downloads/erm-dj-transition-controls-rebased.patch &&
make -C apps/erm/c_src/gtknode4 &&
rebar3 compile
```

For an installed standalone `/opt/erm-user` runtime, rebuild and install your
normal ERM package/release from this source before restarting the service. A
development checkout build does not replace the installed release. The existing
packaging entry is `apps/erm/packaging/userspace/build.sh`. Its README documents
the native package and tar release workflows.

After installing the updated runtime, restart the user service and reopen the
player.

```sh
systemctl --user restart erm-user.service
erm player
```

The native bridge is a separate running process. Recompiling an Erlang module
alone will not give an older bridge the new icon options. No catalog reset or
music reindex is required by this repair.

## Verification

On the 071926 snapshot, 190 listening tests and 79 catalog tests passed on
OTP 28. The six changed production Erlang modules compiled with warnings
treated as errors. Four DJ and three Lens native tests passed under Xvfb.
The Lens checks cover button icons, responsive sizing and keyboard focus.

Run the suites from the repository root with built JSX dependencies available.

```sh
ERL_LIBS=_build/default/lib escript apps/erm/test/dj_catalog_isolated/run.escript
ERL_LIBS=_build/default/lib sh apps/erm/test/dj_listening/run.sh
sh apps/erm/test/dj_controls_native/run.sh
sh apps/erm/test/lens_layout/run.sh
```

The native control tests require GTK4 development files and a display, or Xvfb.
They inspect real GTK buttons, icon images, focusability, tooltips, and accessible
properties. The Erlang suites use real session/catalog logic with isolated
source, player, and voice fixtures. MPV queue protocol cases use a loopback JSON
peer, including EOF racing a skip and an external playlist change.

On the target desktop, play several catalog tracks, press Next during a fetch,
let a track finish naturally, then use Previous and Next to return. Check that
keyboard focus and tooltips identify each icon. To inspect a remaining failure
from `erm shell`, inspect the session, catalog and player state.

```erlang
erm_dj_session:status().
erm_dj_catalog:status().
erm_mpv_proc:status().
```

Session `last_error`, `stage`, and `prefetch` distinguish selection/preparation
from player handoff. Catalog `last_error`, `active_fetch`, `available_bytes`, and
`quota_bytes` distinguish source, Kubo, free-disk-space, and logical quota errors.

The complete DamageBDD umbrella build, live Ektoplazm/Kubo service availability,
and audible playback on the user's desktop were not exercised here. The host
does not permit the existing Unix socket fixtures. The queue tests use
loopback TCP. Production continues to use its Unix socket.
