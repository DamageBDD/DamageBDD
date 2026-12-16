# SudarFS and Damage IPFS

SudarFS is integrated into the existing Damage IPFS runtime as a supervised,
durable receipt journal and local CID-list commitment service. Upload, fetch,
pin retry and reconciliation still use the existing IPFS workers.

This implementation was prepared against the supplied Damage source snapshot
dated 13 December 2026. It does not deploy a running node or submit channel,
contract or payment transactions.

## Review findings and changes

| Finding in the previous implementation | Change |
| --- | --- |
| SudarFS was not a child of the normal IPFS supervisor. | It is the final child of `damage_ipfs_sup`, enabled by default and configurable. |
| The buffer existed only in a process record. | Upload receipts are written to a separate DETS journal and synced before a durable receipt is acknowledged. |
| Successful commitment discarded the CID list. | Receipts and immutable manifests are retained for inspection and reconstruction. |
| `do_commit/1` called `update_ack/2` on its own proposal. | The self-acknowledgement path is removed. Commitment receipts explicitly say `local_commitment`. |
| `damage_channels:update_ack/2` uses a mocked state hash; the supplied vault has no `commit_root` entrypoint. | Legacy channel settings are reported as `unsupported_channel_protocol`; no remote finality is claimed. |
| Uploads ran inside the SudarFS server with the default five-second call timeout. | Uploads finish through the existing bounded IPFS transport before admission to the journal. |
| SudarFS selected the first returned CID, which could be a directory child. | The requested name/root is resolved and ambiguous results are rejected. All returned identities remain in the receipt. |
| Indexing spawned an unlimited number of unmonitored processes. | Optional indexing has a bounded queue, one monitored worker and a deadline. |
| Failed commitment could grow the in-memory buffer without a capacity limit. | Journal entries, bytes, response size, batch size and indexing work have explicit bounds. |

## Public APIs

### Existing uploads

```erlang
damage_ipfs:add({data, <<"hello">>, <<"hello.txt">>}).
damage_ipfs:add({file, "/path/to/report.html"}).
damage_ipfs:add({directory, "/path/to/reports"}).
```

`add/1` returns the original backend result unchanged, including the full
list of add-response objects. If the supervised tracker is enabled, the caller
also attempts to record a successful upload. A recording failure produces a
warning without changing that legacy upload result.

**An `add/1` success means upload success. It is not a durable SudarFS receipt.**
This compatibility boundary is intentional. Use `add/2` when the caller must
know whether tracking and retention intent were accepted.

### Strict receipts

```erlang
{ok, Receipt} = damage_ipfs:add(
    {data, <<"hello">>, <<"hello.txt">>},
    #{purpose => <<"storage-check">>}
).

Cid = maps:get(cid, Receipt).
ReceiptId = maps:get(id, Receipt).
sudarfs:receipt(sudarfs, ReceiptId).
damage_ipfs:pin_status(Cid).
```

`add/2` returns `{ok, Receipt}` only after the resolved root has an accepted
durable recursive-pin intention and the SudarFS receipt has been synced.
The receipt contains the resolved `cid`, every returned identity in `cids`,
the backend add objects in `raw`, metadata and a retention receipt.

Pin acceptance and pin application are separate states. Use `pin_status/1`
for the current retention state; the receipt records what was accepted at the
time of upload. Kubo's add RPC normally pins locally by default; the durable
intention additionally allows the existing reconciler to maintain that desired
state. See the [Kubo add RPC documentation](https://docs.ipfs.tech/reference/kubo/rpc/#api-v0-add).

If upload succeeds and tracking fails, `add/2` returns an error containing
`sudarfs_record_failed` and the original `upload_result`. The upload may already
exist in IPFS, and a pin intention may already exist. Inspect this evidence
before repeating the operation. A journal acknowledgement is never fabricated
to hide partial success.

Non-map metadata is rejected before uploading. Bounds and result validation
are checked by journal admission; a failure at that stage can follow a
successful upload.

### Existing direct SudarFS API

```erlang
sudarfs:put(sudarfs, {file, "/path/to/report.html"}, #{kind => report}).
sudarfs:state(sudarfs).
sudarfs:status().
```

The existing `put/3` entrypoint remains available and accepts data, files and
directories. It calls the internal `damage_ipfs:add_raw/1` transport bypass in
the calling process, then records the response. No upload is performed inside
the journal server, and the automatic `add/1` observer is not invoked twice.

`add_raw/1` exists for this integration. It deliberately provides no journal
receipt and should not replace `add/2` in callers that require one.

`commit_now/1` no longer returns fabricated channel `round` or `state_hash`
fields. Consumers must use the local manifest status described below.

### Local manifests

```erlang
sudarfs:commit_now(sudarfs).
sudarfs:manifest(sudarfs, latest).
```

Each successful commitment stores an immutable local manifest covering a
bounded, oldest-first batch of upload receipts. The receipt reports
`status => local_commitment`. An empty pending batch returns
`{error, empty_buffer}`.

The root commits to the **ordered resolved root CID of each upload**. The full
directory response is retained in each upload receipt; directory child order
does not determine the manifest's list. Metadata and timestamps are retained
for inspection but are explicitly outside the root's commitment scope.

Root-name matching handles the existing importer's full paths, omitted leading
slash, basename-only names, repeated separators, harmless dot components and
Unicode charlists. Conflicting aliases are rejected; a nested child or an
unnamed wrapper cannot silently become the root. Progress-only response rows
without a content identity are currently rejected by strict admission.

Root encoding:

1. ASCII domain `sudarfs:cid-list:v1`, followed by a zero byte.
2. The number of root CIDs as an unsigned 64-bit big-endian integer.
3. For each CID, its byte length as an unsigned 32-bit big-endian integer,
   followed by the CID bytes.
4. SHA-256 of this complete byte sequence.

The manifest declares `root_format`, `root_scope` and
`metadata_committed => false`. Its root is a local commitment hash, not an
IPFS CID, peer signature or blockchain transaction identifier. The format is
versioned and intentionally differs from the old Erlang-term serialization.

## Configuration

Merge this option into the existing `damage.ipfs_runtime` proplist. Retain the
node's existing endpoint, storage directory and other runtime options.

```erlang
{sudarfs, [
    {enabled, true},
    {buffer_limit, 100},
    {commit_interval_ms, 60000},
    {max_entries, 100000},
    {max_journal_bytes, 268435456}
]}
```

The default journal directory is `sudarfs` below the configured IPFS runtime
data directory. A dedicated `data_dir` can be supplied inside these options.
Settings are read when the subtree starts; changing application environment
does not silently change an already running subtree's tracking policy.

Use `{enabled, false}` to omit the supervised tracker. Legacy uploads remain
available; strict receipt requests report that tracking is disabled.

`buffer_limit` and `commit_interval_ms` control automatic **local** manifest
creation. Zero disables the corresponding trigger. A standalone
`sudarfs:start_link/1` instance defaults both triggers to zero; the supervised
runtime supplies the values above. Standalone instances also require the IPFS
pin store for durable retention admission.

The journal has no automatic deletion of audit history. At a configured entry
or byte limit, admission fails explicitly. Existing pending records remain
inspectable and can be committed subject to the manifest's own byte budget.
Increasing a validated limit or designing an explicit archive/rotation policy
is an operator decision; reaching the limit never silently discards records.
The byte budget accounts serialized records and overhead. It is a conservative
logical budget, not an exact measurement of DETS file allocation.

Optional `index_fun` retains the old `{Module, Function}` or two-argument
function form. Indexing is best effort and has a bounded queue and deadline.
Its outcome does not prove retention or change a local commitment into a
remote one. Queued and in-flight index tasks are not replayed after a process
restart. Inspect the indexing counters in SudarFS state.

## Recovery and failure semantics

- Acknowledged journal mutations have completed `dets:sync/1` on local storage.
- Manifests are inserted and synced before the pending watermark advances.
  Recovery derives that watermark from durable manifests.
- Receipts and manifests survive a SudarFS process restart. Reopening the
  journal does not resubmit pin desires, so a later explicit unpin remains
  authoritative.
- An uncertain journal write puts the process into a failed journal state;
  subsequent mutations cannot reuse an identifier or report success.
- Canonical-path and inode ownership guards prevent cooperating SudarFS
  processes in the same BEAM VM from opening the same journal. Use distinct
  IPFS and journal data directories for separate BEAM VMs; DETS files are not
  shared multi-VM databases. The [DETS documentation](https://www.erlang.org/docs/28/apps/stdlib/dets.html)
  describes its shared-user behavior and 2 GB per-file limit.
- SudarFS is the final supervisor child. Its restart leaves the core IPFS
  upload/fetch and pin workers running. A core dependency failure still
  restarts the downstream services in the existing `rest_for_one` order.
- The journal is local storage. It does not introduce an independent remote
  replica, recover bytes deleted from every node, or prove a provider's future
  availability. Back up the journal and maintain the intended content copies
  as separate operational responsibilities.

## Channel and vault review boundary

The old `update_contract/5` / `update_ack/2` path did not establish a verified
peer acknowledgement. SudarFS therefore does not call it automatically.
Without legacy channel options, the anchor status is `not_configured`; with
them, it is `unsupported_channel_protocol`. A real integration needs durable
submission identity, authenticated acknowledgements, retry/reconciliation and
an actual contract interface before reporting external finality.

The supplied `sudarshana_vault.aes` also accepts a staked caller's boolean
`report(cid, true)` without a challenge, assignment, nonce or cooldown. Repeated
successful reports can accrue rewards against the object's endowment. This
review is of the supplied source; it does not establish that this contract is
deployed. The IPFS integration does not connect its receipts to that reward
path. Repairing that protocol is separate from this storage change.

## Verification

Run from the repository root with its normal Erlang/rebar dependencies:

```sh
rebar3 eunit --module=sudarfs_tests,damage_ipfs_tests,damage_ipfs_review_tests
```

The SudarFS suite uses the real journal, supervisor and pin-intention store
with the existing injected IPFS test backend. It targets restart persistence,
root selection, API compatibility, failure boundaries and bounded indexing
without contacting Kubo, a state channel or a payment service. The delivered
validation report records the exact tests and runtime actually executed.

### Executed validation

On 14 December 2026 the changed production modules and new test module compiled
with warnings treated as errors on the available Erlang/OTP 25 runtime.
**All 51 selected EUnit checks passed:** 17 SudarFS cases, nine existing core
IPFS cases, 11 existing IPFS review cases and 14 non-network bounded-reader
checks. Deliberately killed children and rejected corrupt journals emit expected
supervisor/crash reports in the test log; they are assertions of failure
handling, not failed tests.

The complete umbrella/release build, live Kubo transport, Gun streaming HTTP
suite, production OTP 29 deployment and external channel finality were not
exercised here. The source snapshot contains the Damage application, not a
complete checked-out umbrella with its root build configuration. Run the
repository's normal build and the command above in that environment before
rolling this into a running release.
