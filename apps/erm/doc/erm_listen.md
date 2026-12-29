# ERM Listen — autonomous ECAI DJ

ERM's MPV window now opens as a small listening surface: the current track and
artist, progress, Talk, Play/Pause, Next, a request field, Auto and volume. The
dark/jade native GTK layout scrolls on small screens and wraps long titles.
Source and licence information for cached recordings remains accessible in the
track details tooltip. Existing playlist/admin layouts remain available through
`erm_mpv:set_layout/1`.

A matching request in Listen starts a continuous set. Listen keeps the mix in memory and avoids recent repeats when it can. A follow-up that the planner cannot interpret or match leaves an active Auto mix running. **Auto Off** lets the current track finish. **Pause** and **Stop** cancel pending decisions. Opening Listen never starts recording or replaces playback.

The ECDJ discovery window also has **Play one** for a single recommendation. Use **Open ERM Listen** and enter a request for continuous playback.

## Install

Rebuild and install the ERM release you run. For the packaged desktop, restart `erm-user.service` in the user systemd manager and open `erm player`. To switch an existing player to the Listening layout, use the attached `erm shell`:

```erlang
erm_mpv:set_layout(listening).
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

Try these requests.

- `Play ektoplasm tracks` or `Play Ektoplazm tracks`
- `Play ambient from Ektoplazm`
- `Play progressive from Ektoplazm` selects the **Progressive** style. The DJ also recognizes `progessive` in an Ektoplazm style request.
- `Play progressive morning from ektoplasm` selects tracks tagged with both **Progressive** and **Morning**. The local planner recognizes adjacent Ektoplazm style names, including multiword names such as **Deep Trance**.
- `Progressive chill from Ektoplazm` selects tracks tagged with both **Progressive** and **Downtempo**. The catalog planner also accepts `chillout` for **Downtempo**.
- `Play ambient`
- `Play music by Globular`
- `Play jazz around 90 BPM`
- `Play house between 120 and 128 BPM`
- `Play ambient by Brian Eno at 80 BPM`
- `Play ambient from Ektoplazm cached only`
- `Play music for focus` or `Play dark techno`
- `Play album Midsummer` or `Play title Bright by A` with names from your library
- `More like this`, `same artist`, `make it calmer`, `faster` or `slower`
- `Next`, `previous`, `pause`, `stop` or `volume 35`

Listen uses tags to favour calm, focus, dark, energetic and uplifting music. A mood is a preference. Explicit genres and named tracks, albums and artists must match. **More like this** uses the current track’s tags and falls back to its artist when tags are missing. **Same artist** requires a known artist. These follow-ups use local metadata and retain the source and cache constraints. A new selection starts a new mix.

Playback requires matching recordings in the available catalogue. An artist
request does not download that artist's discography. The playlist scans in the
background at startup and every 60 seconds, merging saved source folders with
ERM's current configured folders. While a local scan runs, the DJ can start a matching Ektoplazm recording. It waits for local results when it still needs a matching track or an alternative to the current one.

**Next** takes the next track in the current mix. If the first request has no matches, Listen stays idle. Press **Next** to browse the requested source. A failed follow-up does not turn Auto back on if you switched it off.

### Playing from the cache

The default local folders are Music, Videos and Downloads. An explicit Ektoplazm request skips the local folder scan and includes manual downloads from that source. Among fresh matches with comparable tag relevance, Listen prefers local files and cached audio before a download. It verifies managed files before use. A cache hint in the queue helps ranking and can go stale if files change.

For a mix that requires no new audio downloads, end a supported request with **cached only**. Use `Play cached only` for any local or cached music. Listen applies that limit to the queue, lookahead and previous-track requests. Even when a new cache-only selection misses, the remaining mix is restricted to available files. Missing or damaged recordings cannot trigger a download for that mix. A separate background catalog refresh or an earlier transfer may still run.

Normal Auto mode can fetch a better match, an unseen track or a replacement for a damaged file. It prepares upcoming tracks while the current one plays. The managed cache stores individual tracks. Two different uncached tracks from one release may each require the release archive. A repeated manual release download can reuse a verified provider download with the same release metadata and limits. Older manual imports remain playable but lack this download record.

Artist matching is case-insensitive and exact. A broad genre such as `house`
can match `deep house`. Multiple specified genres must all match. A single BPM
request allows +/-5 BPM; an explicit range is inclusive. Unknown BPM never
qualifies for a tempo request. Title, artist, genre and BPM/TBPM/tempo tags are
read with bounded ffprobe execution during playlist indexing. Decimal tag
precision is preserved during filtering. Tempo is metadata, not an inferred
beat analysis; existing cache entries without BPM cannot satisfy a tempo filter.

### Progress in the Listening player

The Listening layout places the cover beside the track details on wide windows and above them on smaller screens. The album, release year, codec, sample rate, channels and bitrate appear when MPV reports them. The catalog supplies style, BPM and licence details for the current Ektoplazm recording. Hover over the artist or style line for its attribution.

The listening stage fills the window. Use the arrows beside the scene name to cycle through **Orbit**, **Aurora** and **Prism**. They brighten on hover or keyboard focus and accept a tap on touchscreens. Tab to either arrow and press Space to switch scenes. The selected scene stays active when the track changes. At phone widths, a miniature scene sits beside the cover, with the track details and controls below.

Orbit expands its wireframe on a hit, Aurora lifts its coloured ribbons and Prism opens its facets. Stronger attacks produce larger accents. Drag the drawing to change the view. Pausing holds the scene, and GTK’s reduced-motion setting keeps the graphics still.

For local recordings, including cached Ektoplazm tracks, FFmpeg reads short windows of the selected audio stream. The player schedules detected attacks against MPV’s audio position and playback speed. A BPM tag is optional. After a seek, pulses resume when the new window is ready. Streams, external audio tracks and installations without FFmpeg retain the scene’s ambient motion.

The renderer runs in the native GTK node. For a source installation, run `make -B -C apps/erm/c_src/gtknode4` and rebuild the Erlang application. If ERM runs from an installed release, deploy the updated release with the rebuilt `priv/bin/gtknode4` and restart the user service.

Local `ffprobe` and `ffmpeg` read embedded cover art from the active recording, including cached Ektoplazm MP3s. An image with the same filename stem as the track also works. In a directory named for the tagged album, the player can use `cover.jpg`, `folder.png` or a corresponding front image. The record sleeve appears when artwork is unavailable. Extracted covers reuse two private thumbnail files.

The Play ring pulses during playback and rests on pause. Tap Talk to record a request. Its ring follows the microphone input level during capture, then changes state while Whisper transcribes. Tap Cancel to abandon the request.

The line below the request field shows which operation is active, including model interpretation, catalog lookup, ranking, preparing a named track and waiting for MPV. The catalog line updates independently while the window is visible. It reports starter release counts, tracks indexed and pages scanned. An official release download shows bytes received, with a total when supplied by the server. The playback position bar continues to show the position in the current track.

From `erm shell`, inspect the last request or a slow fetch:

```erlang
maps:with([last_request, context, stage, planner, preparing, queue, prefetch, message, last_error],
          erm_dj_session:status()).
maps:with([starter, crawl_state, pages_done, indexed_tracks, active_fetch,
           fetch_queue, charged_bytes, quota_bytes, last_error], erm_dj_catalog:status()).
```

`planner` records the parser used for the current or last request. A simple request such as `play ektoplasm tracks` uses `local`. Free-form phrasing can report `ecai` or `ollama`. The music ranker is reported separately by `erm_dj:status().`

If the player reports no Ektoplazm matches, compare the submitted text in `last_request` with the filters in `context`.

## Automatic scanning and diagnostics

The background scanner keeps playback reads responsive and preserves queue order,
current position, likes and CIDs. Concurrent requests share one scan. Structural
queue changes cancel older scan results. Unchanged files with successfully read
metadata, including files with no genre/BPM tags, reuse persisted scan fingerprints
instead of launching ffprobe again every minute. File or probe changes cause a
refresh. Temporarily unavailable folders and existing queue entries are retained;
the DJ excludes missing files when matching and rechecks them before playback.

`playlist_scan_interval_ms` defaults to 60000 and accepts integers from 1000.
`false` disables periodic scans; startup and request-triggered checks still run.
`playlist:rescan_all/0` requests an immediate scan and shares any scan already in
progress. A scan reads embedded metadata; it does not infer missing genre or BPM.

To identify the exact remaining blockage on the running desktop:

```erlang
playlist:scan_status().
erm_dj_match:diagnostics().
erm_dj_session:status().
```

Scan status includes phase, source folders, unavailable folders, discovered and
processed counts, ffprobe availability, probe failures and the last error. Matching
diagnostics count playable audio tracks and populated genre/BPM tags. A failed
request retains its filters and metadata counts in the session's `last_error`.
The UI distinguishes unavailable folders, missing ffprobe, failed tag reads,
missing requested metadata and a genuine no-match result. Existing cache licence
checks and strict artist/genre/tempo constraints still apply.

Folder traversal stops directory symlink cycles. Shared ffprobe execution uses
literal arguments, a two-second deadline and bounded output; cancelling a scan
also terminates its active probe. The first scan of a large collection may exceed
the DJ's `match_timeout_ms`; scanning continues and can be inspected using the
calls above before retrying the request.

## Configuration

Merge these entries into the existing ERM configuration and substitute actual
paths. Do not replace unrelated application settings:

```erlang
{erm, [
    {erm_mpv_layout, listening},
    {erm_mpv_theme, "listening"},
    {media_dirs, ["/home/USER/Music"]},
    {playlist_scan_interval_ms, 60000},
    {dj_session, #{
        llm_enabled => true,
        model => <<"qwen3:1.7b">>,
        ollama_host => "127.0.0.1",
        ollama_port => 11434,
        ollama_timeout_ms => 12000,
        match_timeout_ms => 120000,
        prefetch_limit => 2,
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

For the standalone desktop, set `prefetch_limit` in the existing `dj_session` map in `~/.config/erm/user.config` and restart the ERM user service. The limit counts upcoming tracks and excludes the current track. The default is 2. Choose an integer from 0 to 8. A value of 0 turns off advance preparation. If only the older `queue_depth` setting is present, its value includes the current track, so `queue_depth => 3` gives a lookahead of 2.

The **Up next** line shows how many tracks are ready against your configured limit. If repeated fetches fail, prefetch pauses for the current track. Inspect `prefetch` in the session status for the error or press **Next** to try the selection again. Auto DJ prepares audio in queue order while the current track plays. It hands the first ready track to MPV so playback can continue at the next boundary. A slow download, a full cache or a change of audio output format can still cause a pause.

### Set up Talk and a wake word

Open **Voice settings** in the Listening player or the **Voice** window. Opening settings lets you inspect the configuration before enabling the microphone.

**Talk** records one request with `arecord` and transcribes it with local `whisper-cli`. It works with wake listening switched off. Leave the executable and model fields empty for automatic discovery, or enter the paths to your installed `whisper-cli` and Whisper GGML model. A configured `whisper-stream` installation can supply a sibling CLI and the same model. Save the settings and tap **Talk** to test the device with a short request.

For hands-free commands, select the wake backend, turn **Wake listening** on and save. With Whisper, enter one or more comma-separated wake phrases. For example, set `computer` and say “Hey computer, pause.” ERM matches the addressed wake phrase case-insensitively.

| Wake backend | What it does |
| --- | --- |
| Whisper | Runs `whisper-stream` against the configured model and matches spoken wake phrases. The stream executable is a separate setting from the DJ’s CLI. |
| Whisper with speaker verification | Uses ERM’s native Whisper worker and its existing speaker verification and VAD settings. |
| Trained phrases (experimental) | Recognises enrolled whole commands. Open Voice Training to set the wake phrase bound to the speaker’s templates. |

With a wake backend that transcribes speech, say “Hey computer, DJ, play music for focus” or “Hey computer, ECAI DJ, more like this”. Recognised music requests can also go straight to the running Listen session. **Next**, **Previous**, **Pause**, **Resume** and **Stop** use that session while it is active. Ask “What is playing?” to hear the current title when available.

Use “Play song” followed by a title for the legacy playlist search. “Ask ECAI” still asks a question. The trained-phrase wake backend handles enrolled commands. For a free-form request use **Talk** or a transcription backend. The DJ’s music planner is configured separately below.

Saved UI preferences override the corresponding application settings. They are stored in `$XDG_CONFIG_HOME/erm/voice.config`, normally `~/.config/erm/voice.config`. Unedited options continue to use the existing ERM configuration. From the running ERM user shell, these calls show the effective settings and the health of the selected wake backend.

```erlang
erm_voice_settings:get().
maps:get(speech, maps:get(checks, erm_voice_health:check())).
```

When the streaming Whisper listener owns the microphone, Talk pauses it for the recording and releases the microphone before transcription. If a separate application, the native Whisper worker or the trained-phrase worker has exclusive access to the device, use a shared ALSA/PipeWire device under `dj_session.voice.input_device` or turn off wake listening before retrying. The temporary recording and transcript are removed after use or cancellation. The default overall request deadline is 45 seconds. If increasing recording or transcription limits, adjust `voice_timeout_ms` to cover both (maximum 180000).

### Connect the desktop DJ to ECAI

For the standalone user service, merge these keys into the existing `dj_session` map in `~/.config/erm/user.config` under `erm`. The default URL below is the DamageBDD gateway on the same machine. Use your gateway’s HTTPS address when it runs on a different host.

```erlang
{dj_session, #{llm_enabled => true,
               intent_backend => ecai,
               ecai_url => <<"http://127.0.0.1:9003">>,
               ecai_model => <<"ecai/chat:latest">>,
               ecai_token_env => "ECAI_OLLAMA_API_KEY"}}
```

Make a DamageBDD account bearer or an ECAI Ollama API key with the `chat` scope available as `ECAI_OLLAMA_API_KEY` in the ERM service environment. You can use a private systemd `EnvironmentFile` referenced by the `erm-user.service` user drop-in. Restart the service after changing its configuration. The DJ sends free-form requests through the gateway’s `/api/chat` endpoint. The account's normal provider routing and billing settings apply.

The default `intent_backend => auto` uses an explicit `ecai_url` first, then a running ECAI pool in the same VM. On a standalone desktop, setting `ECAI_OLLAMA_API_KEY` selects the loopback gateway automatically. With no ECAI configuration or local pool, the DJ uses Ollama. For standalone Ollama, set `intent_backend => ollama` and use the existing `model`, `ollama_host` and `ollama_port` settings. `llm_enabled => false` keeps deterministic commands available. Model output is validated against the DJ action schema before it can influence a selection.

## Integration and limits

`erm_dj_intent` interprets the request. `erm_dj_match` filters candidates and calls the configured music ranker. `erm_dj_session` owns the set, bounded jobs and MPV event subscription. `erm_dj_voice` captures and transcribes one request. All player mutations go through
`erm_mpv_proc`. That owner rejects commands from obsolete DJ jobs, including
requests already queued before cancellation.

MPV normally advances directly to the next staged playlist entry. If Listen observes the end of its own track and no transition follows within 750 ms, it asks the MPV owner to advance only to the expected adjacent entry. A staged track that starts opening has 12 seconds to load. If playback fails, Auto can try one other queued recording. A second consecutive playback failure stops recovery. Manual stops, an unrelated playlist or a lost connection cannot trigger a new mix. Listen also handles `keep-open=yes` by checking that the current entry has reached the end.

The session retains 40 recent IDs. It ranks large catalogs in batches, queues recommended tracks and prepares the next selection during playback. See the quota, eviction and IPFS settings in [Ektoplazm in ERM Auto DJ](ektoplazm-ipfs.md).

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

To check the handoff on a source installation, run `ERM_DJ_TEST_PCM=1 sh apps/erm/test/dj_listening/run.sh` with `mpv` on your path. The optional test plays two adjacent audio segments to a PCM file and compares the output sample for sample. It works without a sound device.

Run the isolated suites from the umbrella root with ERM’s build dependencies available.

```sh
export ERL_LIBS="$PWD/_build/default/lib"
sh apps/erm/test/dj_listening/run.sh
sh apps/erm/test/dj_core/run.sh
escript apps/erm/test/dj_catalog_isolated/run.escript
sh apps/erm/test/voice_isolated/run.sh
sh apps/erm/test/voice/run.sh
```

Set `ECDJ_ECAI_ROOT` only if ECAI is outside `apps/ecai`. The suites use temporary directories and fixture players. On the desktop, also check that a cached mix advances with network access disabled, that Pause holds across a track boundary and that a failed follow-up leaves Auto running. Compare a typed request with the same words through Talk and your wake listener.
