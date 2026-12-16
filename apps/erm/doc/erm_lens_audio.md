# Lens audio repair

Based on `latest-erm.tar(20261216-073211).gz`, with the Lens UI refresh and
current DJ/native changes already present. This is an incremental patch.

## Reproduced fault

With an MP4 containing an AAC tone, Lens started muted as configured. GTK's
media controls reduced the stream gain to zero. The toolbar then cleared
`muted` without restoring the gain: the video continued playing with
`muted=false`, `volume=0`, and no audio samples at the output sink. Scrolling
to a freshly constructed clip produced audio at volume 1.

The native bridge now remembers each player's last positive volume and
restores it when transitioning from muted to unmuted if the gain is zero.
It preserves an existing positive volume. Playback and viewport updates do
not unmute a clip. Default startup remains muted unless configured otherwise.

The download/remux/cache path already preserved audio; no cache deletion or
media conversion change is required.

## Apply and deploy

From the DamageBDD checkout:

```sh
git apply --check ~/Downloads/erm-lens-audio-fix-20261216.patch &&
git apply ~/Downloads/erm-lens-audio-fix-20261216.patch &&
make -B -C apps/erm/c_src/gtknode4 &&
rebar3 compile
```

For the installed `/opt/erm-user` runtime, build and install the updated
package through your normal workflow:

```sh
apps/erm/packaging/userspace/build.sh pkg --target arch
# Install the resulting package, then:
systemctl --user restart erm-user.service
```

The native binary must be replaced together with the Erlang modules.
Compiling the checkout alone does not change the installed service.

Play a clip containing audio and click the speaker button. Test mute/unmute
twice on that same clip, then scroll to the next clip.

## Diagnostics

The Feed details dialog now reports the selected player's audio state.
The same explicit native probe is available in the service console:

```erlang
erm_lens_ui:audio_status().
```

Its `stream` map reports `prepared`, `has_audio`, `muted`, `volume`, `playing`,
the GTK backend type and an error if present. `output_unconfirmed` means that
the player has a decoded audio track, is unmuted and has positive volume;
it cannot prove that physical speakers are audible. Routine `status/0` does
not issue an audio probe. Audio diagnostics are synchronous and can delay UI
requests while waiting for GTK.

Before preparation completes, `has_audio=false` is inconclusive. Once prepared,
it can mean a silent clip or an unavailable audio decoder. For remaining
device-routing problems, inspect `pactl list short sink-inputs` and
`pactl list short sinks` while the video plays.

Arch packages now explicitly require `gst-plugins-base`, `gst-plugins-good`
and `gst-libav` for GTK media playback. Existing dependency pins are preserved;
the package does not select or replace the desktop's audio server. Installing
the `ffmpeg` command alone does not provide GStreamer's decoder/sink plugins.

## Validation

The regression test uses the real Erlang Lens UI and GTK C-node, an AAC tone,
and a private PulseAudio null sink. It records PCM instead of inferring sound
from playback flags. Startup mute produces silence; unmute produces nonzero
samples; scrolling preserves audio; remute produces silence; repeated unmute
restores sound without changing clips.

Validation used OTP 27 and GTK 4.18.6: all 146 isolated Lens tests, 23 media
tests and 33 packaging command-contract tests pass. Native C regressions and
the production bridge build pass. Five actual FPM archive tests were skipped
because FPM and bsdtar are unavailable in the test environment.

```sh
escript apps/erm/test/run_lens_tests.escript
python3 apps/erm/test/test_lens_video_media.py
python3 apps/erm/test/release_packaging_isolated/test_build.py
python3 apps/erm/test/lens_ui_isolated/run_audio.py --out /tmp/erm-lens-audio
```

See `test/lens_ui_isolated/README.md` for the native test dependencies and
isolation details. The media tests also decode retained MP4/AAC and WebM/Opus
audio after remuxing and cache hits. These tests do not exercise the user's
physical speakers or installed OTP 29 service.
