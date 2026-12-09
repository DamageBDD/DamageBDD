# ERM Listen — autonomous ECAI DJ

ERM's MPV window now opens as a small listening surface: the current track and
artist, progress, Talk, Play/Pause, Next, a request field, Auto and volume. The
dark/jade native GTK layout scrolls on small screens and wraps long titles.
Source and licence information for cached recordings remains accessible in the
track details tooltip. Existing playlist/admin layouts remain available through
`erm_mpv:set_layout/1`.

A request starts a continuous set drawn from your local audio library and the
existing ECDJ cache. The DJ remembers the requested artist, genre and tempo for
subsequent selections, avoids recently played tracks, and rotates a small
catalogue after exhausting unseen matches. Auto Off leaves the current track
playing. Pause and Stop cancel pending decisions; opening the UI never starts
recording or replaces playback.

## Install

This replacement patch is rebased onto the supplied
`erm_mpv(20261209-121442).erl`, SHA-256
`6aba21699d3b4c6b0c94dd96d79cffdc87f785b6b71b4cc2478f62a1706b5718`.
It preserves that file's status diagnostics, startup error reporting and
closed-window visibility across delayed GTK startup and layout rebuilds.
Apply this complete replacement instead of the earlier DJ patch. A failed
`git apply --check` did not change your working tree.

All other production-file hunks still target `latest-erm.tar(20261206-035318).gz`, SHA-256
`62a26a9db9b18eec593b65d0f2edb1cf1a84fa477fba9c42a1a362b96205fd47`.
It is based on your saved ERM snapshot, not a live checkout of your current
working tree. ECAI's existing `ecai_music_recommender` and `ecai_dj_package`
modules are required. Their December 9 snapshot was used for validation;
no replacement ECAI implementation is included or needed.

From the DamageBDD repository root:

```sh
git apply --check /path/to/erm-autonomous-dj-rebased.patch
git apply /path/to/erm-autonomous-dj-rebased.patch
rebar3 compile
```

Use your usual ERM build/restart procedure if running the separate desktop
release. Rebuild all ERM modules and restart the ERM application because the
shared track record gained optional title/BPM fields. Old persisted playlist
maps remain readable. Rescan once to populate those new fields:

```erlang
playlist:rescan_all().
erm_mpv:set_layout(listening).
erm_mpv:set_theme("listening").
erm_mpv:show().
```

The session is supervised with the media workers in both normal ERM and the
userspace desktop entry. Greeter/session-host modes do not start it. It starts
idle and does not take over a surviving MPV session after a restart. Requests
and recent session selections are in memory; ECDJ policies and feedback retain
their existing persistence.

## Use

Type a request or tap **Talk**, speak within the recording window, and wait for
local transcription. Tap Talk again to cancel recording or transcription.
The default recording window is eight seconds. Typed requests work without a
microphone or Whisper installation.

Examples:

- `Play ambient`
- `Play music by Globular`
- `Play jazz around 90 BPM`
- `Play house between 120 and 128 BPM`
- `Play ambient by Brian Eno at 80 BPM`
- `Faster`, `slower`, `next`, `pause`, `stop`, `volume 35`

Playback requires matching recordings in the available catalogue. An artist
request does not download that artist's discography. An empty playlist is
indexed from ERM's configured media folders on the first selection request.
The existing fallback folders are Music, Videos and Downloads; DJ candidates
are limited to local audio files and the ECDJ cache.

Artist matching is case-insensitive and exact. A broad genre such as `house`
can match `deep house`. Multiple specified genres must all match. A single BPM
request allows +/-5 BPM; an explicit range is inclusive. Unknown BPM never
qualifies for a tempo request. Title, artist, genre and BPM/TBPM/tempo tags are
read with bounded ffprobe execution during playlist indexing. Decimal tag
precision is preserved during filtering. Tempo is metadata, not an inferred
beat analysis; existing cache entries without BPM cannot satisfy a tempo filter.

## Configuration

Merge these entries into the existing ERM configuration and substitute actual
paths. Do not replace unrelated application settings:

```erlang
{erm, [
    {erm_mpv_layout, listening},
    {erm_mpv_theme, "listening"},
    {media_dirs, ["/home/USER/Music"]},
    {dj_session, #{
        llm_enabled => true,
        model => <<"qwen3:1.7b">>,
        ollama_host => "127.0.0.1",
        ollama_port => 11434,
        ollama_timeout_ms => 12000,
        match_timeout_ms => 120000,
        voice => #{
            whisper_cli => "/opt/whisper.cpp/build/bin/whisper-cli",
            whisper_model => "/home/USER/models/ggml-base.en.bin",
            input_device => "default",
            recording_ms => 8000,
            transcription_timeout_ms => 30000
        }
    }}
]}.
```

Whisper is the default voice backend. The capture adapter inherits existing
native Whisper/device and voice-notes model settings when available. Explicit
`dj_session.voice` values win. It uses `arecord` and local `whisper-cli` because
the native continuous voice stream does not expose an isolated one-shot
transcript API. It does not enable or redirect that ambient command stream.
Use a shared ALSA/PipeWire capture device if another service already owns the
microphone. Recordings and transcripts are temporary and removed after use or
cancellation. The default overall voice deadline is 45 seconds; if increasing
recording/transcription limits, also increase `voice_timeout_ms` appropriately
(maximum 180000).

Straightforward requests use the deterministic parser. Other phrasing uses
the existing `erm_voice_intent:request/4` Ollama transport with a closed JSON
schema. Model inference is capped at 15 seconds and never auto-pulls a model.
Set `llm_enabled => false` for deterministic parsing only. ECAI ranks the
eligible tracks using its existing saved DJ policy and feedback. The model
cannot supply a playback URL, file path or arbitrary command.

## Integration and limits

`erm_dj_intent` plans; `erm_dj_match` filters and calls the real ECAI ranker;
`erm_dj_session` owns the set, bounded jobs and MPV event subscription;
`erm_dj_voice` captures/transcribes one request. All player mutations go through
`erm_mpv_proc`. That owner rejects commands from obsolete DJ jobs, including
requests already queued before cancellation.

The session advances on the owned MPV playlist entry's EOF. It also handles
ERM's `keep-open=yes` setting by observing `eof-reached` and verifying the
current entry and live EOF state before selecting again. Manual Stop, unrelated
track events, disconnects, no matches and playback errors do not create a
retry loop. See the [MPV event reference](https://mpv.io/manual/stable/#events)
and [JSON IPC reference](https://mpv.io/manual/stable/#json-ipc).

The session selects at most 10000 catalogue candidates and retains 40 recent
IDs. It uses metadata-based recommendations and sequential MPV playback.
Beatmatching, crossfades, acoustic BPM estimation, provider streaming and
automatic source downloads are outside this implementation. Existing ECDJ
source/cache operations remain available in `erm_dj` and its catalogue window.

Useful shell calls:

```erlang
erm_dj_session:request(<<"Play house between 120 and 128 BPM">>).
erm_dj_session:listen().
erm_dj_session:cancel_listen().
erm_dj_session:enable(false).
erm_dj_session:status().
erm_mpv:set_layout(classic). % optional legacy view
```

## Verification

With Erlang/EUnit and the umbrella dependencies available:

```sh
ERL_LIBS=_build/default/lib sh apps/erm/test/dj_listening/run.sh
```

Set `ECDJ_ECAI_ROOT` only if ECAI is outside `apps/ecai`. The runner builds
production modules with warnings as errors and isolates fixtures in temporary
directories. The test fixtures are not production backends.

The original implementation's validation on OTP 27 passed 57 feature tests, covering parser/schema and model
transport, real ECAI ranking, playlist metadata migration, cache boundaries,
session lifecycle/EOF/cancellation, voice capture cleanup and UI dispatch.
The existing catalogue/cache/policy suites also passed (36 tests, including
three owner tests shared with the feature runner).

For this rebase, the merged player compiled with warnings as errors and all
three UI tests passed. Two additional regression cases check that status reads
start no services and that a closed window stays hidden before GTK creation,
through startup retries and listening/legacy layout rebuilds. The complete
replacement patch was apply-checked against the December 6 snapshot with the
exact uploaded player substituted; the resulting files matched the validated
tree byte for byte. Other current files from your working tree were not supplied.

The layout was rendered with actual GTK4 widgets at 460px and 320px widths;
long titles and scrolling were inspected. This was a layout fixture, not the
complete gtknode4 session. This host rejects Unix socket binding, so the real
socket fixtures were skipped. Actual microphone input, Whisper inference,
Ollama inference, full umbrella/native build and audible MPV playback remain
desktop smoke checks.
