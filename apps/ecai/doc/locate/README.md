# ECAI Locate benchmark · 18 December 2026

The compact C index with live checks finished ahead of plocate on all ten
median query timings. The full catalogue with history led plocate on eight.
On the varied tree, plocate beat the full catalogue on the one-hit query
and the miss. mlocate built and refreshed its index fastest in both runs.

These are warm, single-machine results on generated names. See the
[reproduction commands](../ECAI_LOCATE.md#benchmark-against-mlocate-and-plocate),
[controlled samples](ecai-locate-controlled.json) and
[varied samples](ecai-locate-varied.json). The JSON includes binary hashes,
versions, individual samples and p95 timings.

## Query latency

Times are median milliseconds, including process start and pipe capture.
**Compact** checks current filesystem entries. **Full** uses live checks
plus a SQLite catalogue with history. **Snapshot** uses the compact database
and returns stored names even for stale or offline paths. mlocate and
plocate searched private databases with visibility checks disabled.

| Workload | Returned | Compact | Full | Snapshot | mlocate | plocate |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Controlled · module_00000011 | 1 | 1.850 | 2.569 | 2.069 | 15.539 | 5.919 |
| Controlled · absent_00000000 | 0 | 1.492 | 1.958 | 1.566 | 14.791 | 2.084 |
| Controlled · group_042 | 1,000 | 4.821 | 5.161 | 3.912 | 16.402 | 7.183 |
| Controlled · QZ | 100 | 2.470 | 2.890 | 2.137 | 15.091 | 4.955 |
| Controlled · .erl | 100,000 | 36.020 | 37.725 | 19.093 | 37.389 | 50.111 |
| Varied · 2562874827ca | 1 | 1.985 | 2.655 | 2.165 | 17.786 | 2.350 |
| Varied · absent_00000000 | 0 | 1.861 | 2.378 | 1.972 | 18.209 | 2.120 |
| Varied · receipt- | 1,000 | 5.719 | 6.076 | 4.676 | 18.698 | 9.192 |
| Varied · QZ | 100 | 3.030 | 3.533 | 2.737 | 16.296 | 5.140 |
| Varied · .erl | 25,026 | 28.551 | 24.000 | 23.649 | 33.812 | 36.033 |

Individual runs vary. For example, the varied broad snapshot query had
a 94.801 ms p95 against plocate's 56.762 ms despite its lower median.
The 21 observations per query give limited precision for tail latency.

## Index cost

Build and refresh times are medians across four independent databases in
milliseconds. Size is total logical bytes after the changed refresh, including
the sidecar for the full catalogue. Snapshot shares the compact database.

| Workload | Engine | Build | Unchanged | Changed | Bytes |
| --- | --- | ---: | ---: | ---: | ---: |
| Controlled | Compact | 121.100 | 137.719 | 100.408 | 573,859 |
| Controlled | Full | 1,993.505 | 482.397 | 542.862 | 66,580,899 |
| Controlled | mlocate | 43.996 | 13.023 | 13.957 | 3,522,239 |
| Controlled | plocate | 454.056 | 271.909 | 269.375 | 657,540 |
| Varied | Compact | 268.032 | 218.229 | 243.285 | 3,156,539 |
| Varied | Full | 1,940.861 | 578.018 | 753.693 | 73,251,387 |
| Varied | mlocate | 49.341 | 10.348 | 12.947 | 2,943,155 |
| Varied | plocate | 507.253 | 403.790 | 379.747 | 2,673,987 |

The controlled corpus repeats Erlang stems in 1,000 directories. The varied
corpus uses deterministic hex stems, mixed extensions and 1,080 directories.
Each starts with 100,000 empty files. After the unchanged scan, 500 paths
are renamed and 500 removed and replaced. All timed tools saw the same tree.
File hashing was off. Every phase and all 1,050 timed queries were checked
against the generated paths, preserving duplicates. Timed queries used the
last build of each engine, rotating engine and query order after warmup.
Validation was outside the timer. The controlled workload also informed
tuning. Use the varied run as a second check on generalization.

Linux 6.18.64 x86-64, ext4, 9 visible logical CPUs, OTP 27, SQLite 3.46.1,
Zstandard 1.5.7, mlocate 0.26 and plocate 1.1.23. The C reader uses up to
four workers for broad plain or NUL-delimited queries. This benchmark does
not measure the ERM UI, hashing, CPU utilization, power or cold-cache behaviour.
