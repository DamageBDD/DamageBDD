# ECAI Locate scaling benchmark

Compare the same native elocate, mlocate and plocate query executables at
1M, 10M and 100M indexed paths. Build, reindex after renames, measure
database-cold and database-warm queries, launch four searches concurrently
and audit every final path. All workload, validation, measurement and
reporting code is C or Erlang. The external reference executables are the
real tools. No shell pipelines are used by the harness.

## Build

Use a regular user, Linux x86-64 with glibc, 4 KiB pages, a local filesystem,
GCC or Clang, Erlang/OTP 27+ with crypto, SQLite, Zstd and OpenSSL 3 headers.
Make the four matching executables available on PATH as mlocate,
updatedb.mlocate, plocate and updatedb.plocate. If your distribution
allows only one package at a time, use separate unpacked tool directories
and matching library paths. Do not use a plocate compatibility alias as mlocate.
Use unprivileged copies without setuid or setgid. Use a private, unwatched
workspace outside any registered roots.

Run from the repository root or the extracted source kit.

```sh
B=apps/ecai/bench/locate_scale
escript apps/ecai/scripts/build_locate.escript --output "$PWD/$B/elocate"
escript "$B/build.escript"
```

The builder compiles the four benchmark binaries beside the scripts.
Use a fresh extraction for a clean build.

## Run

Set W to a new location on the filesystem under test. The run retains its
trees and databases for auditing. Reserve several GiB of space and memory,
plus at least 1,050,000 free inodes for the physical million. Check with
`df -h` and `df -i`. Avoid directories whose paths include any search token.
A 100,000-path smoke run is also supported.

```sh
W="$PWD/locate-work"
mkdir -m 700 "$W"
E="$PWD/$B/elocate"
escript "$B/scale.escript" "$W/one" "$E" 1000000 physical fresh &&
escript "$B/scale.escript" "$W/ten" "$E" 10000000 generated fresh &&
escript "$B/scale.escript" "$W/hundred" "$E" 100000000 generated fresh &&
escript "$B/audit.escript" "$W/one" "$W/ten" "$W/hundred" &&
escript "$B/report.escript" "$W/results" "$W/one" "$W/ten" "$W/hundred"
```

For a fully materialized test, substitute `physical` and a new work directory
at each size. A physical 100M test requires over 100 million free inodes on
ext4. The fixture generator checks inode availability. Provision sufficient
disk space for your filesystem's per-file overhead. Only use directories
created for this benchmark. After auditing, keep the resulting JSON, CSV and
HTML and remove the disposable trees when finished.

Use `resume` only for an interruption during queries in a private, intact run.
It checks source directory and binary metadata and skips existing samples.
If fixture creation, mutation or a build was interrupted, use a fresh work
directory. Never combine samples across helper versions, machines or
different fixtures.

## What the workload measures

* The root itself is excluded. Each leaf contributes one directory and
  9,999 regular filenames. The deterministic naming scheme intentionally
  reuses prefixes and suffixes. Exactly 1% end in .erl. This is a scale
  test on highly regular names, separate from the earlier 100K workloads.
* Physical mode creates independent empty regular files on disk. Generated
  mode keeps real directories with one real file each. A process-local
  glibc readdir/readdir64 fixture supplies the other 9,998 names to each
  index builder using that directory's marker. It is loaded into those
  child processes only. Real databases are written to disk. All search and
  audit processes operate without the fixture. The synthetic names are
  absent from the filesystem, so only indexed-name searches run there.
  Generated build costs exclude most filesystem enumeration and inode work.
  No real-world crawl speed should be inferred from those times.
* The change set renames the first 1,000 entries of every tenth directory.
  In generated mode one real marker rename changes the names presented
  by that leaf. The change and timestamp-settling waits are outside the
  timer. The same private database is refreshed in place. ECAI rebuilds
  its complete posting file. The two updatedb implementations choose how
  much to reuse. Each build and refresh runs once.
* The ECAI compact index uses --paths-only. The comparable reader uses
  --snapshot. Physical mode also runs default live checks against that same
  index. Neither uses the full history store or hashes. The other tools use
  private updatedb output with visibility checks disabled, no bind-mount
  pruning and empty prune lists. No system database is read or changed.
* Every query uses NUL output to a private temporary file. The timer covers
  process startup, execution, output and exit. Outside that interval the
  verifier checks the full path, membership, uniqueness and expected count.
  The separate post-run audit streams all names, marks a bit per ID, verifies
  the exact expected name including every rename and rejects omissions and
  duplicates. The audit uses ECAI's C block reader directly to avoid the CLI
  output cap. Its separate ep_read probe measures open, mmap, checksum and
  structural validation together over five warm calls.

| Case | Literal substring | Expected count |
|---|---|---:|
| One hit | a0001-0042.dat | 1 |
| Old name | a0000-0000.erl | 0 |
| Suffix | -3489.dat | paths / 10,000 |
| New prefix | b0000- | 1,000 |
| Broad | .erl | paths / 100 |

The broadest query reaches the ECAI CLI cap of one million at 100M paths.
The independent full audit verifies the underlying set. The mixed wave
starts four fresh clients behind a pipe barrier, one per non-broad term.
Three warm waves measure burst throughput, including launch overhead.
This does not represent sustained server load, desktop latency or searches
during an update.

## Cache and process accounting

A cold sample fsyncs its own database and requests POSIX_FADV_DONTNEED.
A warm sample reads the whole database before timing. mincore checks
residency page by page before every sample or wave. Any page left in a
cold sample, or any missing warm page, aborts that test. The system page
cache is never globally flushed. Executables, filesystem metadata, storage
controller and host caches remain uncontrolled. Cold live lookups have no
guarantee of cold directory or inode caches.

CLOCK_MONOTONIC measures elapsed time. Linux wait4 provides child user and
system CPU milliseconds, major and minor faults, block input operations
and peak RSS in KiB. CPU percentage is 100 times CPU time divided by
elapsed time and can exceed 100%. Memory-mapped index pages count toward
RSS. Ordinary buffered I/O also uses cache RAM that RSS can omit. The
report shows the largest observed individual process peak. The CSV also
records the sum of peaks in a wave, which can double-count shared pages and
is not a simultaneous memory measurement.

The report uses medians of three per cache condition, maxima for peak RSS
and the ratio of the sum of serial medians to the concurrent median. The
CSV contains every measurement and the JSON preserves executable digests,
OS details and audit totals. Use larger independent runs on your own data
before drawing conclusions about typical performance or tail latency.

To render a saved measurement set without rebuilding the trees, run
`escript "$B/report.escript" "$PWD/replay" --json "$PWD/results.json"`.
The normal report path verifies sample counts, cold and warm residency,
hit counts, worker counts and the audit totals as it imports the run.
Replay assumes an unmodified exported JSON file.
