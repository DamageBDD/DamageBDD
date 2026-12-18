# ECAI Locate

Find a path, check whether a copy still has the same bytes, or trace an older
version to its current location. The local command and the ERM window use the
same per-user index. No ECAI server, model, network connection or root privileges
are needed for these operations.

## Build and install

On Linux, use Erlang/OTP 27+ with `escript` and `crypto`, a C11 compiler,
Linux headers and the development files for SQLite, Zstandard and OpenSSL 3
(`libcrypto.so.3`). The build uses `cc` unless you set `CC` to another compiler
executable. Run these commands as your regular user from the DamageBDD root.

```sh
escript apps/ecai/scripts/build_locate.escript --install &&
    export PATH="$HOME/.local/bin:$PATH" &&
    hash -r &&
    "$HOME/.local/bin/elocate" --native-info
```

The installer compiles one native executable at `$HOME/.local/bin/elocate`.
It upgrades recognized, user-owned installations and refuses unrelated files
and symlinks. Stop an older foreground watcher before upgrading. Use
`--output /absolute/path/to/elocate` to choose another destination. Running
the build without arguments creates `apps/ecai/priv/locate/elocate` for
the checkout's Erlang client. Desktop builds stage their own copy.

The CLI, catalogue writer and watcher run in C. The build, benchmark, test
runner and ERM client use Erlang. The installed CLI uses the shared libraries
for SQLite, Zstandard and OpenSSL. Case-insensitive searches (`-i`) also
load GLib (`libglib-2.0.so.0`).

## Choose an index

Use the default **full catalogue** for ERM, multiple projects, history or
content verification. Add non-overlapping roots on each filesystem.

```sh
elocate --index "$PWD/apps/ecai" --hash
elocate --index "$PWD/apps/erm" --hash
elocate -i ecai_chat.erl
elocate --duplicates --min-size 4KiB
elocate --same-as "$PWD/apps/ecai/src/ecai_chat.erl"
elocate --status
```

The first scan records names and metadata. `--hash` also reads every
regular file, including dotfiles. On subsequent `--index` calls, omitting
the flag preserves the root's policy. `--no-hash` clears its current
digests and stops future hashing. Prior digests remain in history.
`--forget DIR` removes a full catalogue root and its history, leaving the
original files in place.

Use **paths-only mode** for one directory tree when all you need is filename
search. Choose a separate, absolute `ECAI_LOCATE_HOME`. This mode rejects
`--hash` and cannot share a state directory with a full catalogue. The
subshell below keeps the ERM and full catalogue settings unchanged.

```sh
(
    export ECAI_LOCATE_HOME="$HOME/.local/state/ecai/locate-paths"
    elocate --index "$PWD/apps" --paths-only &&
        elocate --update &&
        elocate ecai_chat &&
        elocate --snapshot ecai_chat
)
```

`--update` rescans the registered tree and rebuilds the compact index.
`--forget DIR` removes the compact index for the specified root.

Both index types support **live** and **snapshot** searches. Plain path
queries check current filesystem entries by default. `--snapshot`
returns names as indexed, including paths that have since disappeared and
names on offline roots. Use it with plain text or `-0`. JSON path queries
require live mode. A snapshot match alone gives no evidence that a file is
currently readable or still has the same contents. Use `-0` for paths that
may contain newlines. For labelled offline entries alongside live results,
use `--include-offline` with text or JSON instead. The default limit is
1,000 results. Use `--limit` to raise it to at most 1,000,000.

## Benchmark against mlocate and plocate

See the [measured results and raw samples](locate/README.md) for two
100,000-file workloads.

Use the real `mlocate` and `plocate` executables and their respective
`updatedb.mlocate` and `updatedb.plocate` builders. The Erlang harness checks
version banners and rejects mismatched builder versions. If the packages
conflict, supply separate executable paths with `--mlocate`, `--plocate`,
`--updatedb-mlocate` and `--updatedb-plocate`.

Run as a normal user. Choose an unwatched directory on the drive under test
with enough space for the fixture and fresh indexes for every build round.

```sh
mkdir -p "$HOME/.cache/elocate-bench"
escript apps/ecai/scripts/benchmark_postings.escript \
    --native "$HOME/.local/bin/elocate" \
    --full --corpus controlled --files 100000 --build-runs 4 --runs 21 \
    --work-dir "$HOME/.cache/elocate-bench" \
    --json-out "$HOME/elocate-controlled.json"
```

Repeat with `--corpus varied` and a different output filename to vary
directory depth, filename lengths and extensions. Each run builds private
databases, checks an unchanged rescan and then renames or replaces 1% of
the files for the 100,000-file fixture. No system index is touched.
After every phase the harness checks the complete file and directory list.
It compares sorted, NUL-delimited output from each query against the
generated paths, preserving duplicates. A mismatch invalidates the run.

Compare **snapshot** times with the private mlocate and plocate indexes,
which have visibility checks disabled. **Live** measures the extra work of
checking matches against the filesystem. Both elocate modes query the same
paths-only index. The optional `--full` column uses an independent SQLite
catalogue with history, compressed postings and live checks. The timings exclude SHA-256 hashing,
content verification or duplicate checks.

Timing includes process startup and output capture. The harness rotates the
test order, discards query warmups and excludes validation from the timer.
It reports all samples, medians, nearest-rank p95s and database sizes.
The harness leaves filesystem caches intact between runs.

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
its normal build dependencies, the C build dependencies above,
`apps/erm_user` and root configs. Staging compiles the native helper.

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
| `elocate --snapshot -0 .feature` | NUL-separated indexed paths, including stale and offline names. |
| `elocate --json --limit 200 file` | Machine-readable results with a truncation indicator. |
| `elocate --history module.erl` | Newest first, up to 16 metadata events per path, including removals. |
| `elocate --duplicates --min-size 1GiB` | Rehash candidates and collapse hard links by device and inode. Binary units are used. Empty files are excluded by default. |
| `elocate --same-as FILE` | Hash the reference file and verify matching paths, including the reference if indexed. |
| `elocate --sha256 HEX` | Recheck indexed candidates for the supplied 64-character digest. |
| `elocate --json --identity FILE` | Compute an ECAI identity directly without opening the index. |
| `elocate --include-offline fragment` | Also list explicitly marked, unverified paths from unavailable roots. |
| `elocate --update --json` | Counts and unavailable roots. Full catalogues also report per-root changes, including `rehashed`, `removed` and `skipped`. |
| `elocate --watch --interval 300 --rescan-at 03:30` | Foreground monitoring outside ERM. The daily time is optional. Ctrl+C stops it. |

An empty result is a successful query. Ordinary command errors exit with code
2 and provide `error` in JSON mode. A second watcher for the same index exits
with code 75. The foreground watcher streams one JSON object per online root
after each scan.
A path search reports the recorded hash when the metadata still matches.
Only a fresh content check sets `verified` to true. Missing, unreadable,
changed or symlink-substituted candidates are omitted from verified results.
A zero-match result cannot establish that no copy exists outside the index.

## Storage and refresh behaviour

The default directory is `${XDG_STATE_HOME:-$HOME/.local/state}/ecai/locate`.
Set `ECAI_LOCATE_HOME` to an absolute owner-only directory to override it.
Use paths without symlink components for both the state directory and
registered roots.
Use the same account and environment for the CLI, watcher and ERM session.
Keep the database on local storage. The directory is mode 0700 and the database
is mode 0600. Paths, sizes, digests and history are stored in plaintext. Treat
the catalogue as private. Previously recorded names can remain in history or
offline results after permissions change. Forgetting a root is a logical
deletion, with no guarantee of secure erasure.

### What a rescan covers

The walker indexes regular files and directories below each root. It skips
symlinks, special files, other devices, the state directory, `.git`, `.hg`,
`.svn` and names that are invalid UTF-8. Add separate filesystems as separate
roots. Absolute paths must fit within Linux `PATH_MAX` including the final
NUL. The walker supports up to 512 nested directories including the root.
An unreadable directory aborts the scan to preserve prior entries. The full
catalogue's `skipped` count reports hashing failures, including files that
change while being read. It does not count every traversal exclusion.

A missing root or a different device or inode at the same path marks that
root offline. Reconnect the original filesystem to resume updates. If you
replaced the root intentionally, review its history before using
`--forget DIR` and registering the replacement.

A full `--update` walks online roots in one SQLite transaction. It reuses a
digest only when the file's device, inode, size, mtime and ctime still match.
An aborted walk leaves the last committed catalogue available. File changes
during a scan can still produce a mixture of old and new observations. Run
another update after bulk changes.

Inotify events are batched for up to 200 ms and prompt a rescan of the
registered online roots. Narrower roots reduce the cost for active build
trees. If watch coverage is incomplete, periodic scans continue. Between
scans the watcher checks for root changes about every three seconds.

### Compressed postings in `paths.elp`

Both modes use the local, native-endian ELP1 format. A **posting** identifies
a block that might contain the requested substring. The searcher intersects
posting lists to skip blocks, decompresses the candidates and checks each
reconstructed path literally. Bytes from different filenames in one block
can satisfy the filter, so this final check matters.

| Section | Contents |
| --- | --- |
| Header | Format marker, file length, counts, flags, build time, checksum and a 16-byte generation token. |
| Roots | Absolute path offsets, device and inode, entry count and hash policy. |
| Blocks | Root number, payload offset, compressed size and expanded size. Each Zstandard block holds up to 128 entries from one root. Each entry contains a type byte and a NUL-terminated path suffix. |
| Sorted term directory | Keys for two-byte and three-byte sequences and for triples qualified by the preceding byte's class. Keys fold ASCII letters. Each key points to its block list in the payload. |
| Payload | Root names, compressed path blocks and posting lists. Sparse lists store gaps between increasing block IDs as variable-length integers. Dense lists use a bitmap when that saves space or ties. Terms present in every block require no list bytes. |

One-byte searches consider every block. Case-insensitive queries also
consider every block if the query or index contains non-ASCII text, so
Unicode case folding cannot lose a candidate. Common matches can still
require reading much of the index and writing many results.
The reader checks the whole compressed file on open. For slash-free
literals, the x86-64 build compares 16 possible starts at a time with SSE2.
A portable fallback handles machines without SSE2. Large plain-text and
NUL-delimited queries can use up to four workers. The caller emits each
worker’s batch in index order and enforces the overall result limit.

The writer rebuilds the complete ELP file even on an unchanged rescan.
It builds in memory, syncs a private temporary file and renames it into
place. Allow memory for the builder and disk space for both generations.
The 32-bit offsets and length limit each file to **less than 4 GiB**. Use
separate state directories for larger trees. Rebuild on the target host
when moving between machines with different native layouts.

The reader checks file size, structure and checksum. The checksum helps
detect accidental damage. Anyone able to replace the private index could
also replace its checksum. Compression provides no confidentiality.

* In **full mode**, `index.sqlite3` retains roots, metadata, digests and
  history. A write transaction generates a random token shared by the
  catalogue and ELP header, publishes the ELP file and then commits. Changes
  to roots or entries invalidate the stored token through SQLite triggers.
  If the ELP file is absent, damaged or out of step with the reader's SQLite
  snapshot, ordinary path queries can scan SQLite. For diagnostics, set
  `ECAI_LOCATE_REQUIRE_POSTINGS=1` to fail a path query if it would have to
  scan SQLite. Run `elocate --update` to rebuild. An existing v1 catalogue
  retains its history and hash policy.
  The first successful native write retires the old derived FTS table.
* In **paths-only mode**, `paths.elp` carries a zero token. The only other
  persistent file needed is `write.lock`. There is no SQLite backup. If the
  file is damaged, choose a fresh private state directory and rerun
  `--index DIR --paths-only`.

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

Run the local suite from the repository root with the build dependencies,
OTP 27+ and EUnit. It builds a temporary executable and exercises the Erlang
client, desktop, watcher and benchmark validator in disposable directories.
The optional identity check also needs Erlang headers and GMP development
files.

```sh
escript apps/ecai/scripts/test_locate.escript
LOCATE_TEST_NIF=1 escript apps/ecai/scripts/test_locate.escript
```
