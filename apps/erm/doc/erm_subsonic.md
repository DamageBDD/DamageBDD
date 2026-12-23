# ERM Subsonic music API

ERM can serve its existing local and IPFS-backed DJ catalogue to Subsonic clients
on Android, iOS and desktop. The optional listener belongs to `erm_sup` and needs
no open player window. A phone plays audio on the phone; these requests do not
change the desktop DJ session, MPV playback or its queue.

This implementation uses Subsonic 1.16.1 response formats and advertises the
OpenSubsonic `formPost` extension. It implements the music-library, original-audio
and personal-playlist subset described below. It does not claim every Subsonic
endpoint or every OpenSubsonic extension.

## Apply and build

Apply the patch from the full DamageBDD repository root, after the existing DJ
prefetch update. The source baseline is the 13 December 2026 ERM archive plus the
subsequent DJ/voice/prefetch patches, ending at local patch commit `0540ca9`.

```sh
git apply --check ~/Downloads/erm-subsonic-api.patch
git apply ~/Downloads/erm-subsonic-api.patch
```

The patch changes only `apps/erm`. It adds no dependency: Cowboy, Ranch, cowlib,
JSX and OTP are already part of ERM's dependency/release graph. Rebuild and install
the ERM runtime you actually run. For the standalone Arch package, from the full
repository:

```sh
apps/erm/packaging/userspace/build.sh pkg --target arch
```

Install the resulting package using your existing package workflow. Compiling
the source checkout alone does not update an installed `/opt/erm-user` runtime.
The `apps/erm` source archive alone lacks the umbrella configuration and
`apps/erm_user` required to assemble a complete standalone release.

## Create the dedicated music password

Run as the user who owns the ERM service. This creates a new password only if the
file does not exist, so rerunning it does not break already-configured clients.

```sh
erm_music_config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/erm"
install -d -m 700 "$erm_music_config_dir"
if [ ! -e "$erm_music_config_dir/subsonic.password" ]; then
    (umask 077; openssl rand -hex 32 > "$erm_music_config_dir/subsonic.password")
fi
chmod 600 "$erm_music_config_dir/subsonic.password"
printf 'Password file: %s\n' "$erm_music_config_dir/subsonic.password"
```

The password is the single line inside that file. Enter it into the music app.
ERM removes one trailing newline when reading it. The file must be nonempty,
regular, no larger than 4096 bytes, and inaccessible to group/other users. It is
read at service startup; restart the Subsonic service after rotating it.

## Enable the listener

Merge `subsonic` into the existing `erm` application entry in
`~/.config/erm/user.config` (or `$XDG_CONFIG_HOME/erm/user.config`). Preserve the
other ERM settings. Use the absolute password path printed above; Erlang config
files do not expand `~`, `$HOME` or shell variables.

```erlang
[
 {erm, [
   {subsonic, #{
       enabled => true,
       bind => {127,0,0,1},
       port => 8484,
       username => <<"steven">>,
       password_file => "/home/steven/.config/erm/subsonic.password",
       max_streams => 8,
       max_connections => 64,
       refresh_ms => 60000
   }}
 ]}
].
```

The default loopback address is suitable for an SSH tunnel or local reverse
proxy. To connect directly from a phone on your LAN, bind to the ERM machine's
specific LAN address, for example `{192,168,1,20}`. Use your actual address, not
the example. The phone must be able to route to that address and TCP port 8484.
For access away from home, bind to a WireGuard interface address or use HTTPS.
Keep Kubo's administrative RPC endpoint private; clients never need it.

The API uses the Subsonic token scheme for compatibility, which does not encrypt
music or credentials in transit. Use HTTPS or an encrypted tunnel on networks
you do not trust. Avoid query-string logging at any reverse proxy.

After installing the rebuilt package and saving the config:

```sh
systemctl --user restart erm-user.service
erm shell
```

Then inspect the actual listener in the Erlang console:

```erlang
erm_subsonic:status().
```

Expect `state => running`, the bound address/port, `loading`, `tracks`,
`active_streams` and `last_error`. It does not print the password. Initial
catalogue loading is asynchronous. `ping` and authentication remain available
while music metadata loads. A failed later refresh retains the previous view.

If starting from an already-running ERM development shell, set the same
`subsonic` application environment and call `erm_subsonic:sync().` The optional
service reconciler also starts it on normal user-runtime boot. Listener errors
do not abort the desktop application. The login greeter and display-manager
session host cannot start this service through `start/0` or `sync/0`.

To apply changed listener settings without restarting the entire VM:

```erlang
erm_subsonic:stop().
%% Set the updated application environment before this next call.
erm_subsonic:sync().
```

Editing the config file alone does not reload the running VM's environment.
`sync/0` is idempotent for an already-running listener. To disable it across
restarts, set `enabled => false`; to disable it now as well, update the running
environment and call `sync/0`.

Detaching `erm shell` or tmux leaves a supervised listener running. If your ERM
VM itself was launched inside tmux, that VM still needs to remain running.

### Optional direct TLS

Add this map to `subsonic` when serving HTTPS directly:

```erlang
tls => #{certfile => "/absolute/path/fullchain.pem",
         keyfile => "/absolute/path/privkey.pem"}
```

The files must be readable by the ERM service user. Use a certificate trusted by
the phone for its configured server hostname. The listener allows TLS 1.2 and
1.3. A local reverse proxy can terminate HTTPS instead, with ERM bound to
loopback. `tls` is absent by default, so the default endpoint uses HTTP.

## Connect a player

Choose a Subsonic-compatible server in Amperfy, Ultrasonic or another compatible
client and supply:

| App setting | Value |
| --- | --- |
| Server URL | `http://YOUR_ERM_IP:8484`, or your HTTPS URL |
| Username | `steven`, matching the config |
| Password | The generated password file's single-line contents |
| Playback quality | Original / raw; transcoding disabled |

Enter the server base URL; clients normally append `/rest` themselves. Do not
enter the IPFS CID, gateway URL, or Kubo RPC URL as the music server address.

Each installation has one configured Subsonic account. Its phones share saved
playlists, favourites, ratings and playback history. Their active playback
remains independent. `savePlayQueue` provides a shared explicitly-saved resume
queue; it does not change MPV's queue.

For an Android SSH tunnel with a loopback-bound listener, Termux can forward it:

```sh
ssh -N -L 18484:127.0.0.1:8484 steven@YOUR_ERM_SERVER_IP
```

While that tunnel is running, set the phone client's server URL to
`http://127.0.0.1:18484`. Other phones require their own tunnel, a reachable
private interface, or HTTPS.

## Implemented API

Both `/rest/name` and `/rest/name.view` are accepted. Metadata defaults to XML;
`f=json` selects JSON. GET and form-encoded POST preserve repeated parameters.
Supported authentication is `u+p` (plain or `enc:` hexadecimal) or `u+t+s`, where
the token is the protocol-required MD5 of the UTF-8 password followed by salt.
Normal requests also require `v` and `c`.

| Area | Endpoints |
| --- | --- |
| Connection | `ping`, `getLicense`, `getUser`, `getOpenSubsonicExtensions` |
| Library | `getMusicFolders`, `getArtists`, `getArtist`, `getAlbum`, `getSong` |
| Legacy navigation | `getIndexes`, `getMusicDirectory` |
| Search and lists | `search2`, `search3`, `getAlbumList`, `getAlbumList2`, `getGenres`, `getSongsByGenre`, `getRandomSongs` |
| Optional metadata | `getArtistInfo`, `getArtistInfo2`, `getAlbumInfo`, `getAlbumInfo2` |
| Audio and artwork | `stream`, `download`, `getCoverArt` |
| Playlists | `getPlaylists`, `getPlaylist`, `createPlaylist`, `updatePlaylist`, `deletePlaylist` |
| Annotations | `star`, `unstar`, `getStarred`, `getStarred2`, `setRating` |
| Playback state | `scrobble`, `getNowPlaying`, `savePlayQueue`, `getPlayQueue` |
| View refresh | `startScan`, `getScanStatus` |

All supported album-list modes are implemented: alphabetical by name/artist,
newest, random, genre, year range, frequent, recent, starred and highest-rated.
Empty-query `search3` supports paginated library synchronization. Page sizes
above 500 return an explicit error. Playlist ordering and duplicate recordings
are preserved; `songIndexToRemove` uses zero-based positions in the old list.

Extension discovery is intentionally unauthenticated, as the specification
requires. It exposes capabilities only. All music, artwork and user data need
authentication. Unknown endpoints and unsupported mutations return protocol
errors, rather than successful empty acknowledgements.

`startScan` refreshes the API's view of ERM's existing catalogue; it does not
create a second independent file scanner. Use ERM's existing rescan/index
controls to discover new files or refresh remote source pages. The view also
refreshes every `refresh_ms` milliseconds.

## Audio and cache behavior

Original files support `Content-Length`, `Accept-Ranges`, HEAD, full/open-ended/
suffix byte ranges, HTTP 206 and HTTP 416. Valid multiple-range requests fall
back to the complete representation. Streaming reads 64 KiB chunks under Cowboy
backpressure, rather than buffering a recording in the API process.

Local recordings are rechecked against live playlist identity and the existing
resolved-path cache boundary. Managed recordings use catalogue preparation,
current licence/CID authorization and manifest/hash verification. A stream
lease protects the selected file from quota eviction without replacing the
desktop's reservations. Leases end on normal completion or request-process
death and are not persisted after a restart.

A cold catalogue track is prepared before audio headers are sent. Preparation
can fetch an IPFS starter recording or the existing official-source archive,
so first playback can take longer than cached playback. It remains subject to
the existing quota/free-space limits. An unavailable track returns a media
error so the player can retry. This is original-file delivery, not a progressive
proxy of an unverified remote download.

Cover requests use existing cached/local audio only. They do not fetch an
uncached album merely to obtain artwork. Existing ERM artwork extraction yields
a bounded JPEG thumbnail (up to 256 pixels); missing artwork returns error 70.
Players can display their normal placeholder.

Streaming, downloading, range requests and prefetches do not increment play
counts. A submitted `scrobble` records a play; `submission=false` records current
playback only. This prevents one seek from being counted as another listen.

## Persistence and limits

State defaults to `subsonic/state.term` below Erlang's user-data directory for
ERM (normally `~/.local/share/erm/subsonic/state.term` on Linux). Override with an
absolute `state_file` path if needed. It contains playlist IDs, favourites,
ratings, play counts and saved queue; it contains no API password. It stays
private, uses an atomic replacement, and acknowledges persistent changes only
after the file write/sync/rename succeeds. Current-playback entries are transient.

The state is tied to the configured username. Changing username requires a new
state-file path or an intentional migration; the service will not silently
assign an old account's preferences to a new account. Back up that state file
alongside your existing ERM state.

Current bounds: 100,000 catalogue tracks, 500 records per requested page, 1,000
saved playlists, 10,000 entries per saved playlist, 16 MiB persisted state,
32 KiB query strings, 64 KiB form bodies, and 512 request parameters. The default
eight media slots bound concurrent preparation, streaming and artwork work.

This release serves original audio. `maxBitRate` does not cause conversion;
choose original quality in the client. An explicit differing `format` or
nonzero `timeOffset` is rejected. HTTP byte ranges provide seeking. Formats
remain subject to the player's codec support.

Unknown metadata stays unknown: tracks lacking a known duration report zero;
missing years are omitted. Artwork, metadata and playable-recording availability
depend on the existing ERM catalogue. Optional `sonicSimilarity`, transcoding,
continuous radio, server jukebox control, multiple accounts, administration,
podcasts, bookmarks and public sharing are not implemented or advertised.

## Verification

With dependencies built in the full repository and an OTP development runtime:

```sh
apps/erm/test/subsonic_isolated/run.sh
ERL_LIBS=_build/default/lib escript apps/erm/test/dj_catalog_isolated/run.escript
```

The Subsonic runner compiles the production API with warnings treated as errors,
runs protocol/catalogue EUnit tests, and opens a real Cowboy listener for HTTP
tests. Only its library/media source is injected. It checks login, XML/JSON,
search, modern/legacy navigation, exact audio bytes, HEAD/ranges, artwork,
playlists and restart persistence. It uses Python 3's standard library. EUnit
and xmerl are needed for tests, not added production dependencies.

The catalogue suite exercises the production media adapter against the existing
offline catalogue/IPFS fixtures, including leases, cancellation, cached reuse,
local path checks and absence of MPV calls. Live Kubo/remote fetching and actual
phone-app behavior still require checking on the operator's installation.

The runner discovers `_build/*/lib/*/ebin`, supports `ERL` to select OTP, and
accepts a colon-separated `ERM_SUBSONIC_CODE_PATHS` for external compiled
dependencies. It downloads no dependencies.

Protocol references:

- <https://www.subsonic.org/pages/api.jsp>
- <https://opensubsonic.github.io/docs/api-reference/>
- <https://opensubsonic.github.io/docs/extensions/formpost/>
- <https://opensubsonic.github.io/docs/endpoints/stream/>
- <https://opensubsonic.github.io/docs/endpoints/scrobble/>
