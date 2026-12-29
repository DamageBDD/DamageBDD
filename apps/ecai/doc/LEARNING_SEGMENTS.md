# Segmented ECAI learning store

## Upgrade a node

Use a planned restart with the same service user, state root and environment.
Stop all older ECAI processes, including development shells and any offline
repair tool that might write the same table. The new writer lock cannot stop an
older release from writing DETS. Take a cold backup of the state directory.
Leave `dets/codebase_learning.dets` at its original path, even if opening it
previously failed with `no_more_space_on_file`. No repair script is required.

This implementation targets a local Linux filesystem supporting atomic rename,
directory sync and advisory file locks. It uses Erlang/OTP with crypto, the
util-linux `flock` command on PATH and `/bin/sh`. Reserve space for the original
and the new copy together. Allow time for two full input walks, two source
hashes and readback of the staged data before the supervisor finishes starting.
Check service startup timeouts for large deployments.

Run from the DamageBDD checkout before deploying the rebuilt application.

```bash
command -v flock
escript apps/ecai/scripts/test_learning_store.escript
python3 apps/ecai/test/test_inference_status_recovery_contract.py -v
rebar3 compile
```

The optional capacity tests use disposable data, one fixture at a time, and
need at least 2.2 GiB free under `TMPDIR` and adequate memory if that path is
on tmpfs. One imports an unclosed DETS file close to the allocator limit. The
other writes more than 2 GiB of segmented history, reopens it and writes again.

```bash
escript apps/ecai/scripts/test_learning_store.escript --large
```

Deploy using the normal node workflow. Start one fresh VM with the code-security
supervisor enabled. A temporary `code_security_enabled = false` bypass skips
the store and its migration. Do not hot-load the new backend onto a running
DETS owner. Check the Erlang shell after startup.

```erlang
maps:with([storage, file, legacy_file, segment_bytes, segments, migration,
           event_seq, index_entries, table_info], ecai_learning_store:status()).
```

Expect `storage => segmented`. The `file` field now names the directory.
`migration` is `none` for a fresh store, or records the original file's SHA-256,
closed flag, row count and event sequence. Compare those values with the last
known good state. `table_info` retains the logical set size and reports total
committed bytes. The current event sequence can increase after migration.

## What the first start does

1. The writer obtains an exclusive lock beside the legacy file. The lock is
   released on process or VM exit. Do not unlink the lock file.
2. The importer reads the local, trusted DETS v9 set through its slot index.
   It supports key position 1, phash2 and a checksummed header. This avoids
   invoking automatic repair or building another capacity-limited DETS file.
   It checks the header, slot geometry, bucket counts, keys, event counter,
   revision bounds and unique event numbers from 1 through the counter.
   An unclosed table also undergoes a physical bucket inventory.
3. Every key and value, including unknown two-tuple records, is copied in
   batches to `codebase_learning.segments.import`. The new store is reopened
   and checked against every source row. A second file hash must match.
   Only a verified directory is renamed into place. The original is unchanged.
4. A later boot uses only `codebase_learning.segments`. A failed initial import
   can be retried from the intact original. Interrupted staging files in the
   reserved import directory are disposable. The sibling `.installed` marker
   prevents a missing live directory from causing a stale re-import.

If input is malformed, changed during import, has stale counters, or is
ambiguous, startup fails with a reason under `cannot_open_learning_store`.
Retain the source and staged files. Investigate the reported inconsistency on
a copy or restore a verified backup. Do not remove the source to force an
empty start. The importer cannot recreate writes which never reached disk,
detect every pre-existing payload error or infer missing history. A JSON
summary is insufficient to reconstruct the full store.

## Format, durability and backups

By default numbered files are capped at 128 MiB. A single value can cross
multiple file boundaries. To choose a different cap before first start, put
`{learning_store_segment_bytes, 134217728}` under `ecai` in sys.config.
Accepted values are 4096 through 1073741824 bytes. Existing stores retain the
cap in their manifest. An explicit `segment_bytes` start option takes precedence
when creating a store.

The log appends framed Erlang terms with individual checksums and a running
hash chain. Empty value frames represent deletes. Values use Erlang term
compression. Repair or incident state, its immutable event and the sequence
counter are one commit. Relations and their key list are also one commit.
The owner syncs all affected files, writes and syncs a replacement `HEAD`,
renames it and syncs the directory before publishing the index and replying.
After an uncertain I/O error the owner stops. Check the stored revision before
retrying a request that lost its reply.

On restart, replay checks every committed frame before removing uncommitted
tail bytes. Missing, truncated or corrupted committed data blocks startup.
The in-memory indexes hold keys, offsets, lengths and hashes. Readers fetch
values by location. Disk usage and replay time grow with all writes, including
superseded values. This version does no automatic pruning. Monitor filesystem
space and startup time. No individual segment needs DETS repair.

Back up the whole state root offline or using a consistent filesystem snapshot.
Restore the complete segmented directory and its matching installation marker
together. Do not mix segment files and manifests from different backups.
The retained DETS file covers only the period before migration. Once the
new store accepts writes, starting an older binary on that file creates a
divergent history. Preserve the new directory and use a compatible build.
