# Ektoplazm in ERM Auto DJ

Open the DJ with `erm dj`, or call `erm_dj:start().` from the user ERM shell. With the stock configuration this starts a supervised metadata crawl. The first pass samples ambient, Goa, techno, darkpsy and psy-dub, then follows the main free-music listing to its last page. Duplicate releases from different listings share a single catalog entry. A saved cursor resumes the crawl after restart.

The DJ reads local and manually cached candidates from the existing `erm_music_index` and combines them with the Ektoplazm catalog for ranking. Crawling an Ektoplazm page leaves the local index generation unchanged. IPFS publication uses the Ektoplazm catalog only. It applies the existing artist, genre, tempo, policy and feedback filters. The ECAI backend or the standalone ERM ranker scores matches. Ties rotate across styles. Asking for recommendations only reads metadata. Starting an Auto DJ mix prepares the selected track and prefetches one upcoming selection during playback.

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

Use a local Kubo daemon with the UnixFS add and MFS overwrite options used here. The integration was tested with Kubo 0.38.2. ERM can continue indexing local metadata while Kubo is offline. It retries pending publication and requires a confirmed audio CID before returning a newly prepared recording. `metadata_scope => seed_pages` indexes just the six opening pages. `autostart => false` starts the catalog worker with crawling paused. `erm_dj_catalog:index/0` resumes it. By default the Auto DJ queue holds three recommendations, including the current selection. Set `queue_depth` between 1 and 8 in the existing `dj_session` configuration.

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

Full playback uses the release's official MP3 ZIP. ERM downloads the bounded archive, validates its directory and extracts the one MP3 whose track number and normalized title match the selected catalog entry. An archive with ambiguous names, an unsupported layout or a size over the configured limit yields a fetch error. The Auto DJ can try its next queued recommendation. The whole ZIP travels over the network for each uncached full recording. Only the selected recording is written to disk. Set `audio_variant => preview` to use explicitly associated player streams. Some of those streams are excerpts.

The metadata index can include releases without a supported licence assertion. Playback requires release-specific evidence and respects `commercial`. The shared catalog includes source attribution, available licence information, styles and track descriptors. Ratings, playback history and local paths stay private.

The default 4 GiB budget covers automatic audio managed by this catalog. Admission charges for the local playback copy, the IPFS copy, manifests and estimated UnixFS overhead. Before writing, ERM checks the actual track size and selects eligible victims by ascending recommendation score, oldest use, then ID. Currently playing and queued IDs are reserved. If the available space cannot accommodate a track, the fetch returns a quota error. Eviction removes its generated playback files and its scoped Kubo MFS reference. The metadata remains indexed for future selection.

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

## Included starter snapshot

The companion `ektoplazm-starter.car` contains the six seed pages’ 27 distinct releases and 205 track descriptors. It also includes Code Therapy’s **Existence** from *Scape From Reality* (CC BY-NC-ND 4.0). The demo used a Code Therapy/techno request and the standalone ERM ranking backend. The matching full MP3 was extracted from the official release ZIP and preserved byte-for-byte. [Release and licence attribution](https://ektoplazm.com/free-music/code-therapy-scape-from-reality)

Import the snapshot to browse the metadata or play the sample immediately:

```sh
ipfs dag import ektoplazm-starter.car
ipfs ls QmWHHJFyPT9yQhPsgVdUAuV8WfrwCYnhgE3uxeLutuahSw
ipfs cat bafybeiaylul25v35pfduc4f243hu4373x5glzx75rzkehxe5gwjb2qedwi | mpv -
```

The combined root CID is `QmPZ4o2JpbEeEkvX2g9KZ9Pu6eauXS9EYjpeaTcCPZzxGg`. A normal DAG import pins this snapshot independently of ERM's cache quota. ERM builds its private recommendation index from Ektoplazm when the catalog starts.

## Verification

From the DamageBDD project root with the umbrella dependencies built:

```sh
ERL_LIBS=_build/default/lib sh apps/erm/test/dj_catalog_isolated/run.sh
ERL_LIBS=_build/default/lib sh apps/erm/test/dj_core/run.sh
ERL_LIBS=_build/default/lib sh apps/erm/test/dj_listening/run.sh
```

The catalog suite runs offline by default. Set `ERM_TEST_KUBO_API` to the HTTP API of a disposable local Kubo daemon to include a real storage round trip.
