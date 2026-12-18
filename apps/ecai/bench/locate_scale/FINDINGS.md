# ECAI Locate at 1M, 10M and 100M paths

18 December 2026 · Linux 6.18.64 · x86-64 · AMD EPYC 9V74 guest · nine visible CPUs · ext4 · OTP 27

**Plocate won the single-hit lookup at all three scales. ECAI won the broad search at all three scales.** The earlier 100K result did not generalize to larger indexes. The new corpus is also different, with 9,999 files per directory and regularly repeated affixes. Use the comparisons within this run to study scaling.

## What was measured

ECAI Locate from ce39a53, mlocate 0.26 and plocate 1.1.23. All timing code is C and Erlang. The 1M run created 999,900 physical empty files plus 100 real directories. The workspace had about 1.1 million free inodes. For 10M and 100M the builders received generated directory entries under real directories, with one physical marker file per leaf. Every query used a real on-disk database. Only 1M supports measurement of live file checks. Generated indexing and updates omit most real filesystem work.

The [protocol](README.md) describes the fixture and counter definitions. All 420 timed query processes returned the expected unique paths, including four-way waves. A separate complete audit checked 333 million entries across nine databases after refresh. All 150 cold observations began with zero resident database pages. The 150 warm observations and 30 warm waves began with every database page resident. Host caches were uncontrolled. This measures database cache state, not a cold reboot.

## Search medians, milliseconds

Comparable stored-name lookups. Each cell gives cold / warm medians of three. The broad search returns 1% of the tree.

| Paths | Workload | ECAI snapshot | mlocate | plocate |
|---|---|---:|---:|---:|
| 1M | One hit | 3.93 / 2.35 | 87.61 / 83.53 | 3.74 / 2.10 |
| 1M | 10K hits | 14.90 / 14.14 | 77.54 / 83.55 | 44.38 / 43.29 |
| 10M | One hit | 33.97 / 9.61 | 889.65 / 874.21 | 6.73 / 2.45 |
| 10M | 100K hits | 123.64 / 118.44 | 797.66 / 836.83 | 380.83 / 378.65 |
| 100M | One hit | 90.33 / 64.25 | 8,682.20 / 8,434.01 | 8.00 / 4.42 |
| 100M | 1M hits | 1,183.30 / 1,333.88 | 8,441.14 / 8,196.50 | 3,885.69 / 4,026.88 |

For 1M physical paths, ECAI live checks took 4.05 / 2.54 ms for a single hit and 19.10 / 19.08 ms for 10K hits. A few cold samples beat their warm counterparts. Three samples per condition cannot establish a tail distribution or a reliable difference for near-ties.

## 100M resource and update costs

| Metric | ECAI | mlocate | plocate |
|---|---:|---:|---:|
| Initial build, s | 41.99 | 10.15 | 52.67 |
| Refresh after 1M renames, s | 39.09 | 6.52 | 63.92 |
| Refresh CPU, s | 38.91 | 5.99 | 63.66 |
| Refresh peak RSS, MiB | 1,416.28 | 1.50 | 296.40 |
| Post-refresh database, MiB | 367.02 | 1,526.48 | 469.74 |
| Four simultaneous queries, queries/s | 52.50 | 0.44 | 78.57 |
| CPU time per four-query wave, ms | 258.99 | 35,171.63 | 60.22 |
| Peak child RSS during waves, MiB | 368.43 | 1.13 | 11.20 |

Build and refresh are single observations. ECAI currently rewrites the whole ELP file after the 1% rename workload. The other builders choose their own reuse policies. RSS includes mapped pages. Shared pages and the kernel buffer cache mean RSS is an incomplete measure of total RAM. Burst throughput includes CLI launch and output. The 100M run added the second and third cold samples and additional broad observations in a follow-up pass over the same databases.

## Engineering implications

Opening and validating a warm ELP file alone took 0.68, 6.40 and 57.11 ms at 1M, 10M and 100M, respectively. These are independent medians of five direct calls. The current ep_read routine checksums the entire mapping at open. A rare query pays this cost before it can exploit selective postings. The 100M cold single-hit run read about 367 MiB for ECAI even though only one path was returned.

A useful next experiment is a long-lived reader that validates once per immutable generation and holds the mapped file until replacement. For standalone CLI use, test a versioned format with a checked directory and separately verified posting and path blocks. Retain fail-closed corruption handling and SQLite generation matching. Benchmark either design against this baseline before claiming an improvement.

The included results.json contains raw timings, per-executable SHA-256 digests and audit counts. See README.md to regenerate the HTML and CSV or run the harness on another machine.
