# ERM Lens automatic Shorts feed

Patch base: `latest-erm.tar(20261212-122147).gz`, the December 12, 2026 ERM
snapshot, with the separately attached `erm.app(3).src` configuration.
Application-config hunks use minimal context so the new ECAI Operator comments
are preserved. Run `git apply --check` before applying.
This replacement includes the complete Lens change; it does not require the
December 6 patch to be applied first. Newer Chat scrolling, window identity,
authentication windows and DJ session settings are preserved.

Lens now starts with ERM, fetches verified Nostr video posts immediately, and opens
the native GTK window when the desktop backend is ready. Closing Lens keeps its
window closed until `erm_lens:show/0` is called again. Relay refresh continues in
the background. Headless processes skip GTK; explicit disable settings are
respected.

## Build and launch

Apply the patch from the DamageBDD repository root, then rebuild both the native
node and Erlang modules. An older native binary cannot display the new video
widget.

```sh
git apply --check erm-lens-shorts-20261212-v2.patch &&
git apply erm-lens-shorts-20261212-v2.patch &&
make -B -C apps/erm/c_src/gtknode4 &&
rebar3 compile
```

Restart your usual ERM desktop/user service. From an already running development
node after loading the rebuilt modules:

```erlang
erm_sup:sync_optional().
erm_lens:show().
erm_lens:status().
```

Use a distributed Erlang node for the local C-node backend, as with the existing
GTK desktop. Lens does not start another Erlang VM or a web frontend.

Runtime video support needs `python3`, `ffmpeg`/`ffprobe`, and GTK4's GStreamer
media backend with decoders for the selected MP4/WebM codecs. Pillow remains
needed for photo normalization. The helper reports missing tools and rejected
clips in the card instead of handing remote URLs to GTK.

## Configuration

Merge these entries into the existing `erm` application section of `sys.config`.
Keep your existing GTK port/session settings when enabling the backend.

```erlang
{erm, [
    {gtknode4, [{enabled, true}, {mode, local_cnode}]},
    {lens, #{
        enabled => true,
        show_on_start => true,
        feed_mode => shorts,
        autoplay => true,
        muted_video => true,
        preload_ahead => 2,
        max_video_seconds => 180,
        max_video_bytes => 33554432,
        refresh_ms => 60000,
        window_seconds => 172800,
        page_size => 6,
        interests => [<<"science">>, <<"technology">>, <<"music">>]
    }}
]}.
```

`interests` defaults to `[]`. The example topics are optional hashtag preferences.
Shorts ranking combines freshness, distinct authors' likes/comments/reposts,
hashtag preference and followed authors. Author diversity reduces consecutive
posts from the same account. Ranking is local and deterministic; it is not a
trained recommendation model. Refresh does not reorder the current scroll
position. Existing cards are stable snapshots: use Refresh to apply later
deletion or expiry changes to cards already loaded into the browsing session.

Set `show_on_start => false` to fetch in the background without opening the
window. Set `enabled => false` to disable Lens altogether. `autoplay => false`
requires a play action; `preload_ahead => 0` downloads only the selected clip.
An existing `gtknode4.enabled=false` must be changed to `true` to show the UI.

## Discovery and playback

The Shorts tab includes NIP-71 short-video events (22 and 34236), duration-bounded
normal-video events (21 and 34235), and direct MP4/WebM attachments in ordinary
notes. Photos remain available in the other feed modes. Video discovery has its
own relay subscription budget so ordinary notes cannot consume its entire
sample. The default sources are `relay.divine.video`, `relay.primal.net` and
`nos.lol`; an explicit `relays` list overrides them. Public relay availability
and what authors publish determine the feed;
an empty or unavailable relay is reported rather than replaced with demo posts.

Scroll vertically to change the active clip. Native viewport measurements account
for scrolling, clipping and window visibility. Only the selected visible video
plays; leaving the viewport, hiding/minimizing the window, changing feed modes or
closing the window stops playback. Playback starts muted and can be paused or
unmuted explicitly. The selected clip and the next two clips are downloaded ahead
by default, with bounded workers and cache storage. Late downloads from an older
page cannot attach to a new card.

Media downloads use the existing public-HTTPS checks, byte/time limits and
private local cache. Videos are inspected and remuxed locally before GTK opens
them. Remote manifests and nested network resources are not playback inputs.
Event signatures establish authorship, not media licensing, truth or suitability.
Posts with content warnings remain hidden, and muted authors and supported
author deletions are excluded from fresh snapshots. Lens references author-hosted content; it does not
upload or republish cached clips.

## Checks

The isolated Erlang suite compiles the Lens modules and native bridge adapters
without booting DamageBDD or contacting relays:

```sh
escript apps/erm/test/run_lens_tests.escript
python3 -m unittest discover -s apps/erm/test -p 'test_lens*.py' -v
```

For runtime diagnosis inspect `erm_lens:status()`,
`erm_lens_media:status()` and `erm_lens_sync:status()`. Rebuild the native binary
if the UI reports video support unavailable. Live relay fetching also requires
the existing `gun`, TLS certificate store and Schnorr verification dependency.

Validation performed for this patch:

- 132 Erlang EUnit tests passed on OTP 27, including GTKGS/fake-backend playback,
  stale-event, cache-refetch and bounded scrolling tests.
- 66 Python tests passed, including actual local MP4/WebM inspection/remux and
  helper CLI resource limits. Network responses were mocked for these tests.
- Native GTK 4.18 compilation and the real GTK/Xvfb harness passed for clipping,
  exclusive playback, offscreen/hide pause, delayed portrait sizing, media errors
  and destruction cleanup. The harness uses a controlled media stream.
- The December 12 rebase also passed the six existing native Chat tests, including
  editor submission, window shortcuts, markup/clipboard, secret-entry activation,
  stylesheet loading and follow-scroll cleanup.
- During the original implementation on December 10, read-only websocket discovery returned recent shorts from all three default
  relays. Of 180 sampled events, 169 passed parser compatibility checks; the other
  11 carried content warnings. These samples were not signature-verified or
  played as part of that check, and are not shipped in the patch.

The full DamageBDD umbrella build, real GTK codec playback and minimization under
a desktop window manager were not run here. Rebuild and test in your normal
desktop session. The native harness command is documented in
`doc/gtknode4_protocol.md`.

Protocol references: [NIP-71](https://github.com/nostr-protocol/nips/blob/master/71.md)
and [GTK Video](https://docs.gtk.org/gtk4/class.Video.html).
