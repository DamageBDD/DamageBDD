# Ektoplazm in ERM Auto DJ

Open the DJ with `erm dj`, or call `erm_dj:start().` from the user ERM shell. With the stock configuration this starts the catalog under the user supervisor. It loads the known starter root through local Kubo and crawls live metadata independently. The first pass samples ambient, Goa, techno, darkpsy and psy-dub, then follows the main free-music listing to its last page. Duplicate releases from different listings share a single catalog entry. A saved cursor resumes the crawl after restart.

The DJ reads local and manually cached candidates from the existing `erm_music_index` and combines them with the Ektoplazm catalog for ranking. Crawling an Ektoplazm page leaves the local index generation unchanged. IPFS publication uses the Ektoplazm catalog only. It applies the existing artist, genre, tempo, policy and feedback filters. The ECAI backend or the standalone ERM ranker scores matches. Ties rotate across styles. Asking for recommendations only reads metadata. Starting an Auto DJ mix prepares the selected track and prefetches the upcoming selections during playback.

## Configuration

Merge the following settings into the existing ERM application entry in `sys.config`. The example starts indexing at user-session boot. The stock value for `catalog.enabled` is `on_demand`. Use `false` to turn off the catalog. The login greeter and display-manager session host omit the DJ workers.

```erlang
{dj, #{enabled => true, commercial => false,
       catalog => #{enabled => true,
                    quota_bytes => 4294967296,
                    min_free_bytes => 536870912,
                    ipfs_api => "http://127.0.0.1:5001",
                    metadata_scope => all,
                    page_interval_ms => 3000,
                    audio_variant => full}}}
```

Use a local Kubo daemon with the UnixFS add and MFS overwrite options used here. The integration was tested with Kubo 0.38.2. ERM can continue indexing local metadata while Kubo is offline. It retries pending publication and requires a confirmed audio CID before returning a newly prepared recording. `metadata_scope => seed_pages` indexes just the six opening pages. `autostart => false` starts the catalog worker with crawling paused. `erm_dj_catalog:index/0` resumes it. Auto DJ prepares up to two upcoming tracks by default. Set `prefetch_limit` to an integer from 0 through 8 in the existing `dj_session` configuration. Each prepared catalog recording uses the same audio quota and free-space reserve as a foreground fetch. A limit of 0 disables prefetch. Use `maps:get(prefetch, erm_dj_session:status()).` to see how much of the queue is ready.

## Inspect and play

```erlang
{ok, _} = erm_dj:start().
erm_dj_catalog:status().
{ok, Picks} = erm_dj:recommend(#{tags => [<<"ambient">>]}, 8).
%% After indexing returns matches, play a ranked selection.
[Pick | _] = Picks.
{ok, Played} = erm_dj:play(Pick).
maps:get(ipfs_cid, Played).
```

The same selection and playback path is available in the native DJ. For continuous playback through the session:

```erlang
erm_dj_session:request(<<"play downtempo">>).
erm_dj_session:status().
```

`erm_dj_catalog:release(ReleaseId)` returns the source page, track list, downloads, available licence evidence and metadata CID. `status/0` shows page and release counts, total indexed and eligible tracks, pending IPFS metadata, audio usage, recent errors and the latest metadata directory CID. `pause/0` lets an in-flight page finish. `index/0` resumes at the saved cursor. After a completed pass, `refresh/0` revisits the source. Refreshed release metadata replaces the earlier track descriptors.

## Audio admission and storage

For full playback, ERM first checks for a matching recording in the starter. Other uncached selections use the release's official MP3 ZIP. ERM downloads the bounded archive, validates its directory and extracts the one MP3 whose track number and normalized title match the selected catalog entry. An archive with ambiguous names, an unsupported layout or a size over the configured limit yields a fetch error. The Auto DJ can try its next queued recommendation. Fetching from the official source transfers the whole ZIP for each uncached full recording. Only the selected recording is written to disk. Set `audio_variant => preview` to use explicitly associated player streams. Some of those streams are excerpts.

The metadata index can include releases without a supported licence assertion. Playback requires release-specific evidence and respects `commercial`. The shared catalog includes source attribution, available licence information, styles and track descriptors. Ratings, playback history and local paths stay private.

The default 4 GiB budget covers automatic audio managed by this catalog. Admission charges for the local playback copy, the IPFS copy, manifests and estimated UnixFS overhead. Before writing, ERM checks the actual track size and selects eligible victims by ascending recommendation score, oldest use, then ID. The current recording, prepared recordings and active fetches are protected from eviction. A recommendation that exists only as metadata does not reserve disk space. If the available space cannot accommodate a track, the fetch returns a quota error. Eviction removes its generated playback files and its scoped Kubo MFS reference. The metadata remains indexed for future selection.

A separate free-space check keeps 512 MiB available by default on the playback-cache filesystem. ERM measures available bytes once a minute and again before committing newly downloaded audio. Only local playback files count toward immediately reclaimable space. Configure `min_free_bytes` to change the reserve or set it to zero to disable that check. On Linux the probe invokes `df` directly.

The quota excludes the persistent metadata index, the legacy manual album cache and unrelated files in a shared Kubo repository. Physical reclamation of unreferenced blocks follows the daemon's garbage-collection schedule. ERM leaves repository-wide garbage collection and other applications' pins under the operator's control.

## Reading the IPFS catalog

```erlang
#{catalog_cid := MetadataRoot} = erm_dj_catalog:status().
{ok, MusicRoot} = erm_dj_catalog:music_root().
```

After publication, `MetadataRoot/<release-id>.json` is the IPFS path to one release. The combined `MusicRoot` also contains `catalog/<release-id>.json`, `audio/<track-id>/media` and `audio/<track-id>/attribution.json`. Each root is an immutable snapshot. ERM keeps the current directory in a Kubo MFS namespace derived from the DJ's data directory.

```sh
ipfs ls "$MUSIC_ROOT/catalog"
ipfs cat "$MUSIC_ROOT/audio/$TRACK_ID/attribution.json"
```

The private DETS database and restart journal live in `<data_dir>/ektoplazm-index`. Managed playback files live under `<data_dir>/audio/ektoplazm`. Use one data directory per ERM VM. The catalog verifies the stored manifest before playback and reconciles interrupted writes before admitting another recording.

## Automatic starter and progress

The default starter root is `QmPZ4o2JpbEeEkvX2g9KZ9Pu6eauXS9EYjpeaTcCPZzxGg`. It contains metadata for 27 releases and 205 tracks, plus Code Therapy’s **Existence** from *Scape From Reality* (CC BY-NC-ND 4.0). [Release and licence](https://ektoplazm.com/free-music/code-therapy-scape-from-reality)

After `ipfs dag import ektoplazm-starter.car` prints `Pinned root ... success`, ERM can read this snapshot offline from that Kubo daemon. The catalog also attempts to resolve the configured CID through Kubo when it is unpinned. That succeeds if the blocks are available locally or a peer serves them. Missing blocks trigger a retry while the normal Ektoplazm crawl continues. The loader reads release and attribution metadata first. It opens the bundled MP3 when the DJ selects the track, checks its source, current licence, length and SHA-256, then applies the usual cache quota and playback checks. Other selections use their official source. ERM leaves the original pin under the Kubo operator’s control.

Run `erm shell` as the logged-in desktop user. In the Erlang console:

```erlang
erm_dj_catalog:start().
erm_dj_catalog:status().
erm_dj_session:status().
```

`start/0` returns the supervised worker PID or the startup error. Calling it again returns the existing PID. `status/0` is read-only. Before startup it distinguishes `not_started`, `disabled`, `erm_not_started` and `not_a_user_session`. If the catalog was explicitly disabled, update the existing DJ config or enable it for the current VM:

```erlang
DJ = application:get_env(erm, dj, #{}).
Cat = maps:get(catalog, DJ, #{}).
application:set_env(erm, dj, DJ#{catalog => Cat#{enabled => on_demand}}).
erm_dj_catalog:start().
```

| Field | What it measures |
| --- | --- |
| `starter` | Root, phase (`pending`, `loading`, `ready`, `retrying` or `disabled`), release progress, track count and number of bundled recordings. `pin` is the last observation made while loading the root. |
| `crawl_state`, `pages_done`, `indexed_tracks` | Live source crawl phase, completed pages and total indexed tracks across sources. The crawler discovers further pages as it goes. |
| `pending_metadata`, `jobs` | Metadata awaiting IPFS publication and active worker names. |
| `fetch_queue`, `last_fetch` | Number of waiting audio requests and last successful acquisition. Its source is `starter_ipfs`, `ektoplazm` or `cache`. |
| `charged_bytes`, `quota_bytes`, `available_bytes` | Managed audio usage, logical quota and last measured filesystem space. |
| `car_export`, `last_error` | Backup state, bytes written during export, and the result. Errors are grouped by operation in `last_error`. |

For a five-second status display in the same Erlang shell:

```erlang
Watch = spawn(fun Loop() ->
    io:format("~p~n", [maps:with([state, starter, pages_done, indexed_tracks,
        pending_metadata, fetch_queue, jobs, last_fetch, charged_bytes,
        quota_bytes, car_export, last_error], erm_dj_catalog:status())]),
    receive stop -> ok after 5000 -> Loop() end
end).
%% Stop just the display.
Watch ! stop.
```

To verify managed playback of the bundled track after `starter.state` reaches `ready`:

```erlang
{ok, _} = erm_dj:start().
erm_dj:play(<<"b02919514a9ba79e287582d8ded12bd8a4d36efa687bb2db82a8b1731563517f">>).
maps:get(last_fetch, erm_dj_catalog:status()).
```

The private index remembers a completed bootstrap across restarts. Live release updates take precedence over the starter. Set `dj.catalog.starter_root` to `false` to use only the live catalog and existing live rows, or set it to a trusted immutable root with the same ERM snapshot format. A root switch drops the old starter-only rows from recommendation eligibility when the catalog restarts.

### Save a CAR from the root

For a one-time backup from the running catalog, pass an absolute path. The export runs in a worker:

```erlang
Path = filename:join(os:getenv("HOME"), "Downloads/ektoplazm-starter.car").
erm_dj_catalog:export_starter(Path).
maps:get(car_export, erm_dj_catalog:status()).
```

To automate the backup, set `starter_car_path => "/absolute/path/ektoplazm-starter.car"` inside the existing `dj.catalog` map. At startup ERM verifies an existing complete CAR or creates it from Kubo once the starter is ready. The default creates no backup file. Export uses a bounded temporary file, checks the root, block hashes and graph completeness, and publishes the final path only after verification. An occupied path with invalid or different content returns an error. `starter_car_max_bytes` defaults to 128 MiB and `starter_car_timeout_ms` to 120000. The export reserves `min_free_bytes` on the destination filesystem. Budget for the CAR separately from the managed playback cache and the operator’s pin. Status reports `created` or `existing` on success.

## Verification

From the DamageBDD project root with the umbrella dependencies built:

```sh
ERL_LIBS=_build/default/lib escript apps/erm/test/dj_catalog_isolated/run.escript
ERL_LIBS=_build/default/lib sh apps/erm/test/dj_core/run.sh
ERL_LIBS=_build/default/lib sh apps/erm/test/dj_listening/run.sh
```

The catalog suite runs offline by default. Set `ERM_TEST_KUBO_API` to the HTTP API of a disposable local Kubo daemon to include a real storage round trip. Set `ERM_TEST_STARTER_API` to the API of a disposable daemon holding the pinned starter CAR to verify offline bootstrap and reuse of the full recording.
