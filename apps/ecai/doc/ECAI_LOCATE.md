# ECAI Locate

Find a path, check whether a copy still has the same bytes, or trace an older
version to its current location. The local command and the ERM window use the
same per-user index. No ECAI server, model, network connection or root privileges
are needed for these operations.

## First search

Use Linux and Python 3.10 or newer with the standard SQLite module. From the
DamageBDD repository root, install the command and its watcher together.
The installer uses the source files from this patch and needs no separate download.
It updates its own previous installations and preserves unrelated commands and links.
When upgrading, stop any older foreground `elocate --watch` once with Ctrl+C.
Earlier builds did not participate in the per-index lock.

```sh
python3 apps/ecai/scripts/install_elocate.py && export PATH="$HOME/.local/bin:$PATH" && hash -r
```

Run searches in the same shell after the install succeeds.

```sh
elocate --index "$PWD/apps/ecai" --hash
elocate --index "$PWD/apps/erm" --hash
elocate -i ecai_chat.erl
elocate --duplicates --min-size 4KiB
elocate --same-as "$PWD/apps/ecai/src/ecai_chat.erl"
elocate --status
```

If you prefer to run directly from the checkout, use
`apps/ecai/priv/locate/elocate` in place of `elocate`. The installed command at
`$HOME/.local/bin/elocate` works even when that directory is absent from PATH.
The ERM package also provides `/opt/erm-user/bin/elocate` and creates
`/usr/bin/elocate` when available. All editions use the same state.

A first scan without `--hash` records paths and metadata. Enabling SHA-256
reads **every regular file** in the selected tree, including dotfiles.
Start with a project folder. Add separate mounts individually. On a later
`--index`, omitting the flag keeps that folder's previous policy.
`--no-hash` clears its current digest index and stops future hashing.
Old digests remain in path history. `--forget DIR` removes a root and its
history from the catalogue and leaves the actual files untouched.

## Reproduce the rename test

This demonstration uses a fresh directory and an isolated index. It never
changes the files in an existing project.

```sh
(
    demo=$(mktemp -d) || exit 1
    export ECAI_LOCATE_HOME="$demo/state"
    mkdir "$demo/files"
    printf 'Feature: status check\n' > "$demo/files/run42.feature"
    cp "$demo/files/run42.feature" "$demo/files/copy.feature"
    elocate --index "$demo/files" --hash
    elocate --duplicates
    mv "$demo/files/run42.feature" "$demo/files/archived.feature"
    printf 'edited\n' > "$demo/files/copy.feature"
    elocate --update
    elocate --history run42
    elocate --run run42
    printf 'Demo folder retained at %s\n' "$demo"
)
```

The final search should return only `archived.feature`. DamageBDD normally saves
the input of `damage:execute_data/3` as `<run-id>.feature`. The lookup uses the
unique SHA-256 observed for that exact basename in retained history, then
rehashes current candidates. A changed or reused run ID can be ambiguous.
Inspect `--history` and select a known digest with `--sha256` in that case.
Custom filenames require explicit digest lookup. The local snapshot establishes
byte equality. It cannot attest that a run executed, identify which steps ran,
authenticate a receipt, or substitute for the IPFS feature CID.

## Desktop and deployment

The standalone CLI installer updates only the terminal command. To run the
watcher inside ERM, build the desktop from the full umbrella checkout with
its normal build dependencies, `apps/erm_user` and root configs.

```sh
apps/erm/packaging/userspace/build.sh tar
```

Deploy the resulting build using the
[ERM userspace installation guide](../../erm/packaging/userspace/README.md).
Log back in, or save any work in ERM and run the following as the desktop
user after installing the updated unit and release.

```sh
systemctl --user daemon-reload
systemctl --user restart erm-user.service
erm locate status
```

Open **ECAI Locate** from the launcher, run `erm locate`, or use **Mod+Ctrl+F**
in the bundled herbstluftwm configuration. Under **Folders**, enter an absolute
directory, choose the SHA-256 policy and select **Index folder**. Choose an
existing row to change its policy. **Update all** reconciles registered roots.
Search starts after three characters. Press Enter for a shorter fragment.
**History** lists recorded changes. Select a hashed entry and **Find this
version** to locate surviving copies. **Copy path** preserves the original
path, including embedded newlines. The UI displays at most 100 matches.

## Automatic updates and scheduled rescans

ERM starts one supervised helper in the desktop session without opening a
window. It scans only the online folders already registered in this user's
catalogue. A fresh installation waits for the first folder. Use **Folders**
or `elocate --index "$PWD" --hash` to register a project. Each folder keeps
its own hashing policy. Login screens and session hosts do not index files.

Select **Schedule** to change **Start with ERM**, **Rescan every** (1 to
86400 seconds, default 300), and **Daily at** (local 24-hour time, blank by
default). **Save** applies immediately. Turning automatic scans off stops
ERM's helper and leaves manual searches and updates available. The setting
survives sign-out. **Reload** discards unsaved edits, rereads the saved
configuration and requests a fresh scan when enabled.

Scans run serially. Startup, reload and daily scans also satisfy the periodic
check. The next interval starts after the full scan finishes. File events do
not defer this deadline. A daily check runs when the local time first reaches
or passes the selected time, including after sleep. A startup scan after that
time counts for the day. No separate cron job, system timer or foreground
watcher is required. Scheduling runs while ERM is active.

```sh
erm locate status
erm locate reload
# The updated systemd user unit offers the same action.
systemctl --user reload erm-user.service
```

The herbstluftwm reload hook, `erm_sup:sync_optional/0` and a queued
`erm_dev_reload:reload/0` also request a reload. Ordinary retries of unrelated
desktop services leave the watcher alone. Reload acknowledges the request
before a potentially long scan finishes. The status reports the most recent
scan in this session. It never includes file paths. If the helper exits,
ERM backs off and retries. An `external` state means another watcher already
owns the catalogue. ERM waits for the lock without killing the other process.

Preferences are stored separately from the index in
`${XDG_CONFIG_HOME:-$HOME/.config}/erm/locate.json`. For a 15-minute interval
and an extra scan at 03:30, save these three fields and run `erm locate reload`.

```json
{"enabled":true,"interval":900,"rescan_at":"03:30"}
```

Use `""` to clear the daily time. Invalid edits retain a running configuration.
An invalid file at startup leaves automatic scans off until corrected. To
configure the same settings from the running ERM Erlang shell, use

```erlang
erm_locate_watch:configure(#{enabled => true, interval => 900, rescan_at => <<"03:30">>}).
erm_locate_watch:status().
```

## Command guide

| Operation | Behaviour |
| --- | --- |
| `elocate -i module.erl` | Literal path substring with Unicode case folding. Use `--` before a leading dash. |
| `elocate -0 .feature` | NUL-separated live paths for downstream tools. |
| `elocate --json --limit 200 file` | Machine-readable results with a truncation indicator. CLI default 1,000. |
| `elocate --history module.erl` | Newest first, up to 16 metadata events per path, including removals. |
| `elocate --duplicates --min-size 1GiB` | Rehash candidates and collapse hard links by device and inode. Binary units are used. Empty files are excluded by default. |
| `elocate --same-as FILE` | Hash the reference file and verify matching paths, including the reference if indexed. |
| `elocate --sha256 HEX` | Recheck indexed candidates for the supplied 64-character digest. |
| `elocate --json --identity FILE` | Compute an ECAI identity directly without opening the index. |
| `elocate --include-offline fragment` | Also list explicitly marked, unverified paths from unavailable roots. |
| `elocate --update --json` | Per-root scan statistics including `rehashed`, `removed`, `skipped` and unavailable roots. |
| `elocate --watch --interval 300 --rescan-at 03:30` | Foreground monitoring outside ERM. The daily time is optional. Ctrl+C stops it. |

An empty result is a successful query. Ordinary command errors exit with code
2 and provide `error` in JSON mode. A second watcher for the same index exits
with code 75. The foreground watcher streams one JSON object per completed scan.
A path search reports the recorded hash when the metadata still matches.
Only a fresh content check sets `verified` to true. Missing, unreadable,
changed or symlink-substituted candidates are omitted from verified results.
A zero-match result cannot establish that no copy exists outside the index.

## Storage and refresh behaviour

The default directory is `${XDG_STATE_HOME:-$HOME/.local/state}/ecai/locate`.
Set `ECAI_LOCATE_HOME` to an absolute owner-only directory to override it.
Use the same account and environment for the CLI, watcher and ERM session.
Keep the database on local storage. The directory is mode 0700 and the database
is mode 0600. Paths, sizes, digests and history are stored in plaintext. Treat
the catalogue as private. Previously recorded names can remain in history or
offline results after permissions change. Forgetting a root is a logical
deletion, with no guarantee of secure erasure.

SQLite FTS5 trigrams narrow path candidates and a literal comparison confirms
matches. Short queries and builds without trigram support use a scan. Digests
have a separate index. Directory traversal skips symlinks, special files,
other devices, the state directory and Git, Mercurial and Subversion metadata
directories. Non-UTF-8 names are skipped and counted. Roots on the same
filesystem may not overlap. A missing root or changed device/inode is treated
as offline. If the directory was deliberately replaced, use `--forget` and
register it again after deciding whether to retain its history.

Scans walk directory metadata and reuse hashes for unchanged device, inode,
size, mtime and ctime. Transactions commit one root at a time. Readers can
search the last completed scan during a refresh. A scan is not a filesystem
snapshot. Run an update after bulk changes. Unreadable subtrees may retain
prior records. Skipped counts include hashing failures and files that changed
during reading. Watch mode uses Linux inotify with a 200 ms batching window.
Each event batch reconciles the affected root, so prefer narrower roots for
very active build trees. If watch registration fails, periodic checks continue.
The watcher checks for new, removed and reconnected roots every three seconds
between scans. No paths are broadcast to peers.

## Erlang integration

The Erlang client uses an argument-vector port and the OTP 27+ JSON module.
The default result limit is 100, with an 8 MiB response cap. The command
helper is found under ECAI or ERM priv. Application settings are
`locate_script`, `locate_query_timeout_ms` (120000) and
`locate_scan_timeout_ms` (86400000). The desktop ships the local client alone.

```erlang
ecai_locate:search(<<"ecai_chat">>, #{ignore_case => true}).
ecai_locate:duplicates(#{min_size => 4096}).
ecai_locate:by_run(<<"run42">>).
ecai_locate:by_module(ecai, ecai_chat).
ecai_locate:callers(all, ecai_ollama_pool).
{ok, Id} = ecai_locate:identity(<<"apps/ecai/src/ecai_chat.erl">>).
ecai_locate_identity:resolve(Id).
```

The last three types of operation have additional requirements. Module lookup
and direct caller lookup use an existing, running `ecai_learning_store`.
Callers are learned static relations and can be stale. Module lookup resolves
the recorded source digest to readable byte-identical files. It does not
start learning or change the active branch.

Identity resolution uses the full node's native `ecai:hash_to_curve/2`.
The input is the raw 32-byte SHA-256 digest under the domain
`ECAI-LOCATE:CONTENT-SHA256:V1`. The standalone implementation mirrors the
project's affine Curve25519 mapping, including the even Y convention and
little-endian coordinate bytes. The resolver recomputes and checks the full
identity, then verifies candidate files by digest. A point is a deterministic
identifier. It provides neither secrecy nor proof of authorship. Retain the
digest because a point alone cannot recover file contents.

## Tests

From the repository root, with Python 3.10+ and a development OTP 27+ installed,
run the local suite. It uses disposable directories. The native variant also
needs a C compiler, Erlang headers, OpenSSL and GMP development libraries.

```sh
sh apps/ecai/scripts/test_locate.sh
LOCATE_TEST_NIF=1 sh apps/ecai/scripts/test_locate.sh
```
