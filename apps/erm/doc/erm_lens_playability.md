# Lens playable-video filtering

Incremental change after the Lens audio fix, based on
`latest-erm.tar(20261216-073211).gz` plus that fix.

## Playback behavior

Lens checks a short opening sample before accepting a downloaded or cached
clip. Metadata probing alone cannot detect every corrupt payload: the helper
now decodes up to three video frames and eight optional audio frames, within
one second of media time and a four-second wall timeout. It retains audio and
accepts legitimate silent videos.

The updated native player separately reports when its installed decoder has
prepared the clip. Preloaded players stay paused. Only the selected, visible,
prepared player may autoplay. Each source has an identity so a delayed event
from a replaced decoder cannot mark the new clip ready or reject it.

Failed clips are removed from the displayed feed. Lens tries another media
candidate on the same post where available, otherwise moves to the next post
and replenishes its bounded preload queue. Pause and mute preferences survive
the transition. Failures discovered during preloading do not restart the
currently playing clip.

Preparation that never completes is skipped after
`video_prepare_timeout_ms` (default 10000; allowed 1000–60000). Existing
download workers retain their bounded timeout. Missing local tools, an
entirely missing native media backend, or an unwritable/full cache stop
preloading and show a repair message; they do not cause Lens to reject the
whole feed as bad content. Refresh after repairing the local problem.

## Retry policy

Failure memory belongs to this Lens UI session and retains at most 512 source
digests. It never removes signed Nostr events from the verified store.
Ordinary refreshes and feed changes keep recently failed sources filtered.

| Failure | Automatic retry eligibility |
| --- | --- |
| Corrupt, unsupported or native decoder failure; policy limits | After 1 hour |
| HTTP 404 or 410 | After 10 minutes |
| Network failure, timeout or unknown failure | After 1 minute |

Repairing a host or installing a decoder does not require clearing the media
cache. Use **Retry skipped videos** in Feed details or the empty state to
recheck skipped sources immediately.
If no playable candidates remain, Lens shows an empty state with recovery
actions instead of repeatedly cycling through broken cards.

This preflight checks the opening sample, not every frame of a remote clip.
Later corruption and backend errors are handled by automatic skipping. Slow
hosts and an empty ready queue can still require loading time; this change
does not promise zero buffering under every network condition.

## Apply and install

From the DamageBDD checkout with the previous audio fix applied:

```sh
git apply --check ~/Downloads/erm-lens-playable-feed-20261217.patch &&
git apply ~/Downloads/erm-lens-playable-feed-20261217.patch &&
make -B -C apps/erm/c_src/gtknode4 &&
rebar3 compile
```

For an installed `/opt/erm-user` service, rebuild and install its package:

```sh
apps/erm/packaging/userspace/build.sh pkg --target arch
# Install the resulting package, then:
systemctl --user restart erm-user.service
```

Update the native bridge and Erlang modules together. A checkout compile does
not replace the installed service. Older native bridges retain helper-level
validation but cannot provide the new decoder-readiness guarantee.

## Reproduce the checks

```sh
escript apps/erm/test/run_lens_tests.escript
python3 apps/erm/test/test_lens_video_media.py
python3 apps/erm/test/lens_ui_isolated/run_failures.py --out /tmp/erm-lens-failures
```

The native fixture harness uses real GTK decoding and deliberately corrupt
local media, with deterministic feed responses. It makes no live relay or
wallet requests. See `test/lens_ui_isolated/README.md` for prerequisites.

## Validation

Validated on Erlang/OTP 27 and GTK 4.18.6 with GStreamer:

- 165 Lens EUnit tests, including nine focused UI transition cases.
- 29 Python media tests, including metadata-valid corrupt payloads, real
  audio-bearing/silent clips, and preserving cached files on local failures.
- Production `gtknode4` build and native readiness, lifecycle and audio tests.
- Actual `GTK_MEDIA=none` detection with a valid video file.
- Four real GTK failure scenarios: consecutive bad clips, paused/unmuted
  recovery, offscreen preload failure, and an entirely unplayable sample.
- A 360px populated rendering, pause/resume and scrolling check.
- Eight private PulseAudio sink states: actual PCM after unmute and scrolling,
  silence after mute, repeated unmute, and preserving a lowered volume.

This isolated validation does not replace a full DamageBDD/OTP 29 release
build or a test of your installed desktop's codecs and audio device.
