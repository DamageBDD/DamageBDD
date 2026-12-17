# Native Lens rendering check

From the repository root:

```sh
python3 apps/erm/test/lens_ui_isolated/run.py --out /tmp/erm-lens-captures
```

Requirements: Erlang/OTP and `ei` development files, a C compiler,
`pkg-config`, GTK4 development/runtime packages, a GTK media backend with
H.264 decoding, `ffmpeg` with libx264/drawtext, Python 3 and Xvfb. On Debian,
the GTK media backend is supplied separately by `libgtk-4-media-gstreamer`.
For a relocated installation, expose its modules through `GTK_PATH` and use
`GTK_MEDIA=gstreamer`. The harness downloads nothing and does not modify the
installed runtime.

The default run starts a private Xvfb and captures empty, populated and
verification-unavailable Lens
at 360×840, 480×840, 1280×1000 and 1880×1000. `--widths 360,1280` and
`--scenes empty,populated` select subsets. `--display :99` uses a display
already controlled by the caller. In an isolated container that blocks Unix
sockets, `--tcp` uses a temporary TCP Xvfb with access control disabled;
use that option only inside an isolated test environment.

This is the real `erm_lens_ui`, GTKGS/controller and native C-node. The test
C-node includes the production bridge source, adding capture and a native
button-signal driver. Only the feed, sync and media-service responses are
fixtures: no relay connection, wallet, signing or download is performed.
FFmpeg generates a local MP4 visibly labeled **LENS TEST FOOTAGE**. It is
decoded and played by GTK's actual media backend.

Each scene writes a native PNG, widget-allocation TSV and runtime log. The
combined `results.json` records window dimensions, horizontal overflow,
button heights, feed height, prepared videos and concurrent playback.
Checks require compact buttons, at least 55% of window height for the feed,
a substantial video stage, real video decoding and exactly one playing
video. The 360px populated case additionally emits the native play-button
signal twice and checks pause/resume through the real bridge, then scrolls
the real GTK scroller and checks playback transfers to the next video. The empty
screen also verifies that GTK accepted the production stylesheet.

Build products and generated media stay in the requested output directory.
The harness raises errors rather than silently substituting mocked GTK
widgets or static images when native dependencies are unavailable.

## Actual audio output check

```sh
python3 apps/erm/test/lens_ui_isolated/run_audio.py --out /tmp/erm-lens-audio
```

This additionally requires PulseAudio, `pactl`, `parec` and AAC decoding in
the GTK media backend. It creates an MP4 with a 440 Hz AAC test tone, starts
a private PulseAudio server with only a null sink, and records that sink's
PCM monitor. No host audio server, microphone or physical output is used.

The test activates the real Lens speaker button through GTKGS and checks
silence while muted, nonzero PCM after unmuting, continued audio after
scrolling to the next video, silence after muting, and a second successful
unmute. It also checks GTK's detected audio track and actual volume. Merely
having `muted=false` is insufficient: a stream with zero gain is silent.
An additional lowered-volume roundtrip confirms that unmuting preserves a
chosen level instead of always resetting it to maximum. The on-demand
`erm_lens_ui:audio_status/0` report must agree with the native stream state.

`audio-results.json` records RMS, peak and native stream state; the `.s16le`
files contain only the generated test tone. This verifies audio delivery to
the private sink, not the user's speakers or desktop mixer configuration.
In containers that prohibit Unix sockets, `--tcp` uses an authenticated
loopback PulseAudio endpoint with an ephemeral private cookie, plus the
isolated TCP Xvfb transport described above. All test servers are stopped
on completion or failure.

## Unplayable clip transitions

```sh
python3 apps/erm/test/lens_ui_isolated/run_failures.py --out /tmp/erm-lens-failures
```

This uses the same native requirements as the rendering check. It presents
real corrupt local files to GTK while keeping feed and download-service
responses isolated. This deliberately exercises decoder failure after the
media worker boundary; it does not bypass validation in production.

The four cases cover two consecutive corrupt clips before a valid video,
the same transition with playback paused and sound enabled, an offscreen
preload failure while preserving the user's controls, and an entirely
unplayable sample. Failed cards must leave the actual rows/widgets, refresh
must respect the failure quarantine, and scrolling must select the next
prepared clip with at most one native player active. An all-failed sample
must settle without a retry loop. Native mute/volume preferences must survive,
and each state must fit a 360-pixel window. Unique URLs keep each fixture independent.

`failure-results.json` contains the UI selections and native playback counts.
Each scene also writes snapshots and widget allocations. The optional
`--tcp` transport has the same isolated-container restriction as above.
