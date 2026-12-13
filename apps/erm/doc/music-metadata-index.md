# Persistent music metadata discovery

ERM pre-indexes the metadata already extracted by `playlist` into a private,
loadable index. A supervised `erm_music_index` worker starts immediately after
the playlist in normal ERM media sessions. No ECAI application or NIF is required
for local discovery.

The first build waits for the existing background scan. Subsequent requests read
small playlist/DJ revision tokens and query artist, genre-token and BPM postings.
They do not copy the playlist, run ffprobe or inspect every audio file. Genre
matching and fractional BPM boundaries retain the existing hard-filter rules.
Repeat avoidance happens before the 10,000-candidate scoring bound, so a specific
match beyond the first 10,000 catalogue rows is reachable.

## Use in ERM

Ordinary `erm_dj_match:recommend/3` calls automatically use the index. To build
ahead of the first recommendation or refresh changed files immediately:

```erlang
{ok, _} = erm_music_index:start().
{ok, Count} = erm_music_index:refresh().
erm_music_index:status().

{ok, Tracks} = erm_music_index:select(#{
    artist => <<"Example Artist">>,
    tags => [<<"ambient">>],
    tempo => #{min => 80, max => 100}
}).
```

`refresh/0` forces a playlist rescan and waits for the metadata index. The scan
reuses the playlist's persisted ffprobe cache for unchanged files. It does not
download music. The normal periodic playlist scan also refreshes eligibility;
the existing default is 60 seconds. Membership changes, completed scans, cached
release changes and relevant configuration changes invalidate the index.
Shuffle, cursor movement, likes and CID updates do not invalidate it.

The default snapshot is `music-metadata.index` beside `playlist:state_file/0`.
With no path overrides, this is `$XDG_STATE_HOME/erm/music-metadata.index`, or
`$HOME/.local/state/erm/music-metadata.index` when XDG state home is unset.
Normal ERM user sessions load this snapshot automatically during worker startup;
no recommendation, `select/1` or `refresh/0` call is needed. If it is absent or
corrupt, startup builds and saves a replacement from the configured music roots.
The background worker reconciles current source availability before becoming
ready. Inspect the selected paths without starting any workers:

```erlang
erm_music_index:default_path(). % sibling of the current playlist state file
erm_music_index:path().         % includes an explicit music_index.path override
erm_music_index:status().       % actual running path, phase and loaded flag
```

An explicit index path takes precedence over the default; the worker never
silently loads a different snapshot instead. Wait for `phase => ready` in status
before inspecting `loaded`/`postings_reuses` after an asynchronous startup.
Set a different path before starting the worker:

```erlang
application:set_env(erm, music_index,
    #{path => "/home/alice/.local/state/erm/music-metadata.index"}).
```

The file contains a versioned, uncompressed Erlang term with prebuilt postings,
metadata and a SHA-256 integrity digest. Loading verifies schema, bounds,
postings coverage and the digest using safe term decoding. A restored index is
reconciled with the current playlist and licence eligibility before serving
requests. Identical metadata reuses the loaded postings. Corruption triggers a
rebuild; a failed snapshot write leaves discovery usable in memory and is
reported by `status/0` until a later refresh saves successfully. `generation`
changes only when index contents change; `postings_builds`, `postings_reuses`,
`writes`, `snapshot_dirty` and `last_error` describe its operation.

For direct offline use of the portable index:

```erlang
{ok, Index} = erm_music_index_data:load(SnapshotPath).
Matches = erm_music_index_data:query(Index, #{tags => [<<"house">>]}).
```

An unsupervised client that starts only `playlist` and `erm_dj` retains the old
matching path. Start `erm_music_index:start_link/0` explicitly in that client's
supervision tree to use pre-indexing. Read-only diagnostics/status never start
workers or scans.

## Export a genuine ECAI disk index

When the ECAI modules are compiled and on the code path, export a new directory:

```erlang
{ok, Info} = erm_music_index:export_ecai(
    "/home/alice/.local/state/erm/ecai-music-20261213").

{ok, Context} = ecai_music_index:load(
    "/home/alice/.local/state/erm/ecai-music-20261213").
try
    {ok, Hits, Meta} = ecai_music_index:search(
        Context, <<"example ambient">>, 20),
    {Hits, Meta}
after
    ok = ecai_music_index:close(Context)
end.
```

This creates actual ECAI ECS1 postings, a DETS docstore and manifests, using
`ecai_terms` and the bounded ECAI text query engine. It does not start ECAI or load
a NIF. The original track metadata, including licence evidence, album, local
reference and fractional BPM, remains in the docstore. Artist is projected into
ECAI's `name` field, album and genre words into `text`, with title and complete
genre tags indexed directly.
This text query is separate from ERM's exact artist/genre/BPM matching policy.
Binary queries use final-token prefix matching and AND completed tokens; use
`#{text => <<"example ambient">>, matching => exact}` for exact tokens.

Use `ecai_music_index:load/1` to open exports read-only and relocate them safely.
Load, search and close a context in the same Erlang process, because it owns a raw
segment handle. Existing native `ecai_disk_search` consumers can read the format
at its original build path, but their writable DETS open may change its checksum.
The music loader avoids that mutation. An existing destination is never replaced.
An ERM-only VM returns `{error, ecai_music_index_unavailable}` for export and
continues local discovery normally.

## Bounds and source integrity

The portable index supports up to 100,000 input records and a 128 MiB snapshot;
metadata collection also has a tighter aggregate-memory bound. Invalid individual
metadata rows are isolated, and conflicting duplicate IDs fail the build. Native
ECAI export supports up to 100,000 tracks, 16 KiB per track and 128 MiB aggregate
metadata, 1,000,000 distinct terms and 5,000,000 postings. Titles/artists/albums
are bounded to 1,024 UTF-8 bytes and tags to 64
entries of 128 bytes. Native query limits are returned in `Meta`, including
`truncated` and its reasons; inspect those fields when displaying search results.

Only existing local audio and cached releases that pass the current ECDJ licence
policy enter the runtime index. Missing/offline files are excluded even though
the playlist may preserve their rows for later reconnection. Cache paths and
symlink aliases cannot become ordinary local tracks. Both the configured cache
and the running DJ's cache remain protected during configuration changes.
Playback still re-resolves the selected playlist path or cached manifest and
verifies the media before use. External filesystem changes become discoverable
at the next scan or explicit refresh, rather than at each query.

Both index formats contain metadata and local references, never audio. Files are
private (0600; native export directories 0700) and exports are explicit. These
checksums detect changes; they do not grant copyright permission or authenticate
a remote publisher. Indexing a local recording does not authorize distribution.
No network publication, NFT minting, magnet-link distribution or audio copying
is performed by this feature. Imported ECAI artifacts are for trusted local use.

Existing extraction uses file mtime/size and probe identity to reuse tags. A file
edited while preserving both mtime and size can evade that existing cache. No
audio-based mood, key or energy analysis is inferred by this metadata index.

## Verification

Run the isolated suites with an Erlang/OTP toolchain; the existing DJ suites also
need JSX on the code path:

```sh
apps/erm/test/music_index_data_isolated/run.sh
apps/erm/test/music_revision_isolated/run.sh
apps/erm/test/music_index_isolated/run.sh
apps/erm/test/music_index_ecai_isolated/run.sh
apps/ecai/test/music_index/run.sh
apps/erm/test/dj_core/run.sh
apps/erm/test/dj_matching_isolated/run.sh
apps/erm/test/dj_scan_isolated/run.sh
apps/erm/test/dj_session_isolated/run.sh
```

The suites cover persistence, malformed/corrupt snapshots, hard-filter parity,
late catalogue matches, query scan avoidance, source refresh, configuration
changes, cache/licence boundaries, write retry, and the genuine ECAI disk format.
They exercise OTP workers directly without GTK, MPV playback or a live music
download. Existing source reload can load these modules, but adding the new
supervised child to an already running media tree requires starting
`erm_music_index:start/0` once or restarting that ERM media session.
