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
