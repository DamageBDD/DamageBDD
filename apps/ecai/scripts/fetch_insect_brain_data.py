#!/usr/bin/env python3
"""Build the bounded, attributed insect-brain demo dataset (Python stdlib only).

The browser loads the checked-in snapshot: no credentials, installation, or
multi-gigabyte connectome download is required when opening the dashboard.
This maintenance command refreshes source material in a cache, validates it,
then writes immutable content-addressed data files and atomically publishes
the manifest last. Existing payloads remain available to in-flight readers.
Network, checksum and validation failures leave the current manifest untouched.
Use --verify-only for an offline integrity check.
"""

from __future__ import annotations

import argparse
import collections
import concurrent.futures
import csv
import gzip
import hashlib
import io
import json
import math
import os
from pathlib import Path
import re
import struct
import sys
import tarfile
import tempfile
import threading
import time
import urllib.request


SCHEMA = "ecai.insect-brain.v1"
MANIFEST_SCHEMA = "ecai.insect-brain.manifest.v1"
NAVIS_COMMIT = "ce0919b0f8ed4f36c7adfb1709829a1cd8c59c2d"
NAVIS_BASE = f"https://raw.githubusercontent.com/navis-org/navis/{NAVIS_COMMIT}/navis/data/"
SYNAPSE_BASE = "https://storage.googleapis.com/neuroglancer-janelia-flyem-hemibrain/v1.2/synapses/"
SYNAPSE_URL = SYNAPSE_BASE + "spatial0/0_0_0?generation=1607813535801636"
GRAPH_URL = "https://storage.googleapis.com/hemibrain/v1.2/exported-traced-adjacencies-v1.2.tar.gz?generation=1608664696223156"
IDS = ("1734350788", "1734350908", "722817260", "754534424", "754538881")
SWC_SHA = {
    "1734350788": "6615db78957e22d24864f82aa76bdfad83da26358c7b8893e902e5604be600a6",
    "1734350908": "c770ad9cabb3e69b478eea67b607e60a5d238ce7736a2c8632b8315e6bfeded4",
    "722817260": "9148036d2dcfa9e326f06965af22ae5635012614bb0cc8dbb874005159eea646",
    "754534424": "4a76f16e96acc2b4e47bccc6d10d0fa34c769ea7b4bca25c760a69469ace5ab4",
    "754538881": "3a7755b9573a46f3369084d8608e3f6ed1a357ac46130229c65cdbd7e9f9882f",
}
SYNAPSE_SHA = "c2ebcd799b2a207f97b901ecc1293f6415f98c9e0bca5296a7b422f467e7e954"
GRAPH_SHA = "07d8946eb0c4e3a5cb23d5769c9817847494f9fcadbc0ca239eed7bbd5555cf7"
LICENSE_URL = "https://creativecommons.org/licenses/by/4.0/"
DEFAULT_OUT = Path(__file__).resolve().parents[1] / "priv/static/data/insect-brain"


def digest(data):
    return hashlib.sha256(data).hexdigest()


def json_bytes(value):
    return (json.dumps(value, separators=(",", ":"), ensure_ascii=False, allow_nan=False) + "\n").encode()


def atomic_write(path, data, mode=None):
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(prefix="." + path.name, dir=path.parent)
    try:
        with os.fdopen(descriptor, "wb") as output:
            output.write(data)
            if mode is not None:
                os.fchmod(output.fileno(), mode)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


class Fetcher:
    def __init__(self, cache, timeout=15, deadline=240):
        self.cache = Path(cache)
        self.cache.mkdir(parents=True, exist_ok=True)
        self.timeout = timeout
        self.deadline = time.monotonic() + deadline
        self.receipts = {}
        self.lock = threading.Lock()

    def request(self, url, byte_range=None, max_bytes=64 * 1024 * 1024):
        headers = {"User-Agent": "ECAI-insect-brain-data/1.0"}
        if byte_range:
            headers["Range"] = f"bytes={byte_range[0]}-{byte_range[1] - 1}"
        for attempt in range(2):
            remaining = self.deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("Dataset refresh exceeded its total time limit")
            try:
                with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=min(self.timeout, remaining)) as response:
                    if byte_range and response.status != 206:
                        raise ValueError(f"Source ignored byte-range request: HTTP {response.status}")
                    chunks, length = [], 0
                    while True:
                        if time.monotonic() >= self.deadline:
                            raise TimeoutError("Dataset refresh exceeded its total time limit")
                        chunk = response.read(1024 * 1024)
                        if not chunk:
                            break
                        length += len(chunk)
                        if length > max_bytes:
                            raise ValueError("Source exceeded the bounded download size")
                        chunks.append(chunk)
                    data = b"".join(chunks)
                    if byte_range and len(data) != byte_range[1] - byte_range[0]:
                        raise ValueError("Truncated byte-range response")
                    return data
            except Exception:
                if attempt:
                    raise
        raise RuntimeError("Unreachable download state")

    def cached(self, name, url, expected=None, decode_gzip=False):
        path = self.cache / name
        if path.exists():
            data = path.read_bytes()
        else:
            data = self.request(url)
            if decode_gzip and data.startswith(b"\x1f\x8b"):
                data = gzip.decompress(data)
            if expected and digest(data) != expected:
                raise ValueError(f"SHA-256 mismatch for {name}; source was not accepted")
            atomic_write(path, data)
        if expected and digest(data) != expected:
            raise ValueError(f"Cached file {name} failed SHA-256 verification; remove it and retry")
        with self.lock:
            self.receipts[name] = {"url": url, "sha256": digest(data), "bytes": len(data)}
        return data


def murmur_u64(value):
    """Low 64 bits of MurmurHash3 x86_128, seed=0, for one LE uint64.

    Neuroglancer specifies x86_128, not the similarly named x64_128 hash.
    The eight-byte specialisation avoids any third-party Python dependency.
    """
    mask = 0xFFFFFFFF

    def rotate(x, n):
        return ((x << n) | (x >> (32 - n))) & mask

    def mix(x):
        x ^= x >> 16
        x = (x * 0x85EBCA6B) & mask
        x ^= x >> 13
        x = (x * 0xC2B2AE35) & mask
        return (x ^ (x >> 16)) & mask

    k1, k2 = value & mask, (value >> 32) & mask
    h1 = (rotate((k1 * 0x239B961B) & mask, 15) * 0xAB0E9789) & mask
    h2 = (rotate((k2 * 0xAB0E9789) & mask, 16) * 0x38B34AE5) & mask
    h1, h2, h3, h4 = h1 ^ 8, h2 ^ 8, 8, 8
    h1 = (h1 + h2 + h3 + h4) & mask
    h2, h3, h4 = (h2 + h1) & mask, (h3 + h1) & mask, (h4 + h1) & mask
    h1, h2, h3, h4 = map(mix, (h1, h2, h3, h4))
    h1 = (h1 + h2 + h3 + h4) & mask
    h2 = (h2 + h1) & mask
    return h1 | (h2 << 32)


def parse_synapses(blob):
    count = struct.unpack_from("<Q", blob)[0]
    if count < 1 or count > 50000 or len(blob) != 8 + count * 40:
        raise ValueError("Unexpected Neuroglancer spatial sample structure")
    records = [struct.unpack_from("<8f", blob, 8 + i * 32) for i in range(count)]
    identifiers = struct.unpack_from("<" + "Q" * count, blob, 8 + count * 32)
    if any(not math.isfinite(value) for record in records for value in record):
        raise ValueError("Non-finite coordinates in source")
    return records, identifiers


def resolve_annotations(fetcher, records, identifiers, count, workers, mapping_file=None):
    eligible = [i for i, record in enumerate(records) if min(record[6:]) >= 0.5]
    count = min(count, len(eligible))
    selected = [eligible[i * (len(eligible) - 1) // max(1, count - 1)] for i in range(count)]
    cache = fetcher.cache / f"annotation-map-{count}.json"
    candidate = Path(mapping_file) if mapping_file else cache
    if mapping_file and not candidate.is_file():
        raise FileNotFoundError(f"Annotation mapping file does not exist: {candidate}")
    if candidate.exists():
        mappings = json.loads(candidate.read_text())
        if len(mappings) != count or [r["index"] for r in mappings] != selected:
            raise ValueError("Annotation mapping does not match the deterministic sample")
        for row in mappings:
            if row["id"] != str(identifiers[row["index"]]):
                raise ValueError("Annotation mapping IDs do not match the pinned spatial source")
        return mappings, len(eligible)

    # Fetch each 128 KiB fixed shard index once; subsequent reads are tiny ranges.
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        indexes = list(pool.map(lambda shard: fetcher.request(SYNAPSE_BASE + f"by_id/{shard:x}.shard", (0, 131072)), range(8)))

    def resolve(index):
        identifier = identifiers[index]
        hashed = murmur_u64(identifier >> 10)
        mini, shard = hashed & 8191, (hashed >> 13) & 7
        url = SYNAPSE_BASE + f"by_id/{shard:x}.shard"
        start, end = struct.unpack_from("<QQ", indexes[shard], mini * 16)
        block = gzip.decompress(fetcher.request(url, (131072 + start, 131072 + end)))
        if len(block) % 24:
            raise ValueError("Invalid Neuroglancer minishard index")
        n = len(block) // 24
        values = struct.unpack("<" + "Q" * (3 * n), block)
        current, offset = 0, 131072
        for j in range(n):
            current += values[j]
            offset += values[n + j]
            size = values[2 * n + j]
            if current == identifier:
                record = gzip.decompress(fetcher.request(url, (offset, offset + size)))
                actual = struct.unpack_from("<8f", record)
                if actual != records[index]:
                    raise ValueError("By-ID geometry differs from the pinned spatial sample")
                cursor, related = 32, []
                for _ in range(2):
                    cardinality = struct.unpack_from("<I", record, cursor)[0]
                    cursor += 4
                    if cardinality != 1:
                        raise ValueError("Expected exactly one presynaptic and postsynaptic neuron")
                    related.append(str(struct.unpack_from("<Q", record, cursor)[0]))
                    cursor += 8
                return {"index": index, "id": str(identifier), "pre": related[0], "post": related[1]}
            offset += size
        raise ValueError(f"Annotation {identifier} is absent from its source index")

    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        mappings = list(pool.map(resolve, selected))
    atomic_write(cache, json_bytes(mappings))
    return mappings, len(eligible)


def parse_swc(identifier, raw):
    rows = [line.split() for line in raw.decode().splitlines() if line.strip() and not line.startswith("#")]
    lookup = {int(row[0]): i for i, row in enumerate(rows)}
    points, soma = [], None
    for i, row in enumerate(rows):
        if len(row) != 7:
            raise ValueError("Invalid SWC row")
        parent = int(row[6])
        if parent != -1 and parent not in lookup:
            raise ValueError("SWC references a missing parent")
        point = [round(float(value) * 0.008, 4) for value in row[2:5]]
        points.append(point + [lookup[parent] if parent != -1 else -1])
        if int(row[1]) == 1:
            soma = i
    return {"id": identifier, "points": points, "somaIndex": soma, "type": "DA1_lPN", "region": "AL(R) / LH(R)"}


def build(fetcher, mappings, eligible_count, synapse_records, synapse_ids, swcs, graph):
    # Read selected CSV members directly; do not extract untrusted archive paths.
    folder = "exported-traced-adjacencies-v1.2/"
    with tarfile.open(fileobj=io.BytesIO(graph), mode="r:gz") as archive:
        neuron_rows = csv.DictReader(io.TextIOWrapper(archive.extractfile(folder + "traced-neurons.csv")))
        annotation = {row["bodyId"]: row for row in neuron_rows}
        sites = collections.defaultdict(list)
        for row in mappings:
            record = synapse_records[row["index"]]
            sites[row["pre"]].append(record[:3])
            sites[row["post"]].append(record[3:6])
        chosen = (set(sites) | set(IDS)) & set(annotation)
        edges, source_edges, source_weight = [], 0, 0
        table = csv.DictReader(io.TextIOWrapper(archive.extractfile(folder + "traced-total-connections.csv")))
        for row in table:
            source_edges += 1
            weight = int(row["weight"])
            source_weight += weight
            if row["bodyId_pre"] in chosen and row["bodyId_post"] in chosen:
                edges.append({"source": row["bodyId_pre"], "target": row["bodyId_post"], "weight": weight})
        region_weights = collections.defaultdict(collections.Counter)
        table = csv.DictReader(io.TextIOWrapper(archive.extractfile(folder + "traced-roi-connections.csv")))
        for row in table:
            weight, roi = int(row["weight"]), row["roi"]
            if roi == "NotPrimary":
                continue
            if row["bodyId_pre"] in chosen:
                region_weights[row["bodyId_pre"]][roi] += weight
            if row["bodyId_post"] in chosen:
                region_weights[row["bodyId_post"]][roi] += weight

    morphologies = [parse_swc(identifier, swcs[identifier]) for identifier in IDS]
    morphology = {item["id"]: item for item in morphologies}
    nodes = []
    for identifier in sorted(chosen, key=int):
        if identifier in morphology:
            sample = [point[:3] for point in morphology[identifier]["points"]]
            xyz = [sum(point[d] for point in sample) / len(sample) for d in range(3)]
            position_kind = "morphology_point_centroid"
        else:
            sample = sites[identifier]
            xyz = [sum(point[d] for point in sample) * 0.008 / len(sample) for d in range(3)]
            position_kind = "sampled_synapse_centroid"
        regions = region_weights[identifier]
        region = sorted(regions, key=lambda name: (-regions[name], name))[0] if regions else "Unassigned"
        nodes.append({"id": identifier, "x": round(xyz[0], 4), "y": round(xyz[1], 4), "z": round(xyz[2], 4),
                      "region": region, "type": annotation[identifier].get("type") or "Unclassified",
                      "instance": annotation[identifier].get("instance") or "", "positionKind": position_kind,
                      "sampleSiteCount": len(sites[identifier])})

    limitations = [
        "This is a sampled hemibrain anatomy dataset, not a whole-brain neural emulation.",
        "The point cloud contains 10,025 sampled synaptic pairs (20,050 endpoints), not 20,050 neurons. Endpoints are not deduplicated.",
        "Sampled node positions are centroids of the displayed synaptic sites; morphology nodes use mean skeleton coordinates. Neither is a soma estimate.",
        "A neuron's displayed region is its largest annotated primary ROI by summed incoming and outgoing synapse count in the source table.",
        "Graph weights are anatomical synapse counts. They do not specify electrical strength, neurotransmitter sign, delays, learning, or measured activity.",
        "All animation, stimulation and ECAI state transitions are illustrative mathematical models, not recorded neuronal activity or validated biological predictions.",
        "The source spatial0 tile is the single coarse tile covering the complete hemibrain volume. It is a level-of-detail sample and is not statistically representative of neurons.",
        "The five NAVis morphology samples share the native hemibrain 8 nm coordinate frame. Their upstream connectome revision is not explicitly recorded; their exact NAVis commit and file hashes are pinned separately.",
    ]
    counts = {"neurons": len(nodes), "edges": len(edges), "edgeSynapses": sum(edge["weight"] for edge in edges),
              "sampledSynapses": len(synapse_records), "synapticSites": len(synapse_records) * 2,
              "resolvedSampleSynapses": len(mappings), "eligibleSampleSynapses": eligible_count,
              "morphologies": len(morphologies), "morphologyPoints": sum(len(item["points"]) for item in morphologies),
              "morphologySegments": sum(sum(point[3] != -1 for point in item["points"]) for item in morphologies),
              "sourceNeurons": len(annotation), "sourceEdges": source_edges, "sourceSynapses": source_weight}
    meta = {"title": "Drosophila hemibrain", "organism": "Drosophila melanogaster", "dataset": "Janelia hemibrain v1.2",
            "version": "1.2", "unit": "µm", "coordinateFrame": "Native hemibrain; isotropic 8 nm voxels converted to micrometers",
            "license": "CC BY 4.0", "licenseUrl": LICENSE_URL,
            "attribution": "Scheffer et al. (2020), HHMI Janelia FlyEM and collaborators; morphology examples distributed by NAVis / Philipp Schlegel.",
            "paper": "https://doi.org/10.7554/eLife.57443", "source": "https://www.janelia.org/project-team/flyem/hemibrain/",
            "counts": counts, "limitations": limitations,
            "selection": f"{len(mappings)} evenly spaced annotations among the spatial0 sample with both confidence scores >=0.5; retain IDs present in the v1.2 traced-neuron table; add five DA1 projection neuron morphology examples.",
            "nodePosition": "Sampled synapse centroids; full skeleton point centroid for the five detailed morphologies",
            "morphologySource": {"repository": "https://github.com/navis-org/navis", "commit": NAVIS_COMMIT,
                                 "upstreamVersion": "Hemibrain; exact upstream revision unspecified in NAVis example data"}}
    return {"schema": SCHEMA, "meta": meta, "nodes": nodes, "edges": edges, "morphologies": morphologies,
            "synapses": {"points": [[round(value * 0.008, 4) for value in record[:6]] for record in synapse_records],
                         "confidence": [[round(record[6], 5), round(record[7], 5)] for record in synapse_records],
                         "ids": [str(identifier) for identifier in synapse_ids]}}


def validate_dataset(data):
    if data.get("schema") != SCHEMA or not data.get("nodes") or not data.get("edges"):
        raise ValueError("Missing dataset schema, neurons or connections")
    ids = {node["id"] for node in data["nodes"]}
    if len(ids) != len(data["nodes"]):
        raise ValueError("Duplicate neuron IDs")
    for node in data["nodes"]:
        if not all(math.isfinite(node[axis]) for axis in ("x", "y", "z")):
            raise ValueError("Invalid node position")
    for edge in data["edges"]:
        if edge["source"] not in ids or edge["target"] not in ids or not isinstance(edge["weight"], int) or edge["weight"] <= 0:
            raise ValueError("Invalid connection")
    if len({(edge["source"], edge["target"]) for edge in data["edges"]}) != len(data["edges"]):
        raise ValueError("Duplicate directed connection")
    for morphology in data["morphologies"]:
        size = len(morphology["points"])
        for i, point in enumerate(morphology["points"]):
            if not (-1 <= point[3] < size) or point[3] == i or not all(math.isfinite(value) for value in point[:3]):
                raise ValueError("Invalid morphology parent or coordinate")
    synapses = data["synapses"]
    if not (len(synapses["points"]) == len(synapses["confidence"]) == len(synapses["ids"])):
        raise ValueError("Synapse columns differ in length")
    for point, confidence in zip(synapses["points"], synapses["confidence"]):
        if len(point) != 6 or not all(math.isfinite(value) for value in point):
            raise ValueError("Invalid synaptic-site coordinates")
        if len(confidence) != 2 or not all(math.isfinite(value) and 0 <= value <= 1 for value in confidence):
            raise ValueError("Invalid synapse confidence")
    actual_counts = {
        "neurons": len(data["nodes"]), "edges": len(data["edges"]),
        "edgeSynapses": sum(edge["weight"] for edge in data["edges"]),
        "sampledSynapses": len(synapses["points"]), "synapticSites": len(synapses["points"]) * 2,
        "morphologies": len(data["morphologies"]),
        "morphologyPoints": sum(len(item["points"]) for item in data["morphologies"]),
        "morphologySegments": sum(sum(point[3] != -1 for point in item["points"]) for item in data["morphologies"]),
    }
    for key, count in actual_counts.items():
        if data["meta"]["counts"].get(key) != count:
            raise ValueError(f"Dataset count mismatch: {key}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT)
    parser.add_argument("--cache-dir", type=Path, default=Path(tempfile.gettempdir()) / "ecai-insect-brain-v1.2")
    parser.add_argument("--mapping-file", type=Path, help="Reuse a previously resolved, validated annotation mapping")
    parser.add_argument("--resolved-synapses", type=int, default=256)
    parser.add_argument("--workers", type=int, default=8)
    parser.add_argument("--timeout", type=int, default=20)
    parser.add_argument("--deadline", type=int, default=300)
    parser.add_argument("--verify-only", action="store_true")
    args = parser.parse_args()
    if args.verify_only:
        manifest = json.loads((args.out / "manifest.json").read_text())
        if manifest.get("schema") != MANIFEST_SCHEMA or not re.fullmatch(r"[a-f0-9]{64}", manifest.get("sha256", "")):
            raise ValueError("Invalid dataset manifest")
        if manifest.get("dataset") != f"brain-{manifest['sha256']}.json":
            raise ValueError("Dataset filename does not match its content hash")
        blob = (args.out / manifest["dataset"]).read_bytes()
        if manifest["sha256"] != digest(blob) or manifest["byteLength"] != len(blob):
            raise ValueError("Bundled dataset does not match its manifest")
        validate_dataset(json.loads(blob))
        mapping = manifest["annotationMapping"]
        if not re.fullmatch(r"[a-f0-9]{64}", mapping.get("sha256", "")) or mapping.get("file") != f"annotation-map-{mapping['sha256']}.json":
            raise ValueError("Invalid annotation-mapping filename")
        mapping_blob = (args.out / mapping["file"]).read_bytes()
        if digest(mapping_blob) != mapping["sha256"] or len(json.loads(mapping_blob)) != mapping["count"]:
            raise ValueError("Annotation mapping does not match its manifest")
        print(json.dumps({"verified": True, "sha256": digest(blob), "counts": manifest["counts"]}))
        return
    if not (1 <= args.workers <= 16 and 2 <= args.resolved_synapses <= 2048 and 1 <= args.timeout <= 60 and 1 <= args.deadline <= 900):
        raise ValueError("Workers, sample count, timeout or deadline exceeds supported bounds")
    fetcher = Fetcher(args.cache_dir, args.timeout, args.deadline)
    synapse_blob = fetcher.cached("spatial0.bin", SYNAPSE_URL, SYNAPSE_SHA, decode_gzip=True)
    records, identifiers = parse_synapses(synapse_blob)
    mappings, eligible_count = resolve_annotations(fetcher, records, identifiers, args.resolved_synapses, args.workers, args.mapping_file)
    print(f"Resolved {len(mappings)} sampled synaptic pairs", flush=True)
    swcs = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as pool:
        futures = {pool.submit(fetcher.cached, f"swc/{identifier}.swc", NAVIS_BASE + f"swc/{identifier}.swc", SWC_SHA[identifier]): identifier for identifier in IDS}
        for future in concurrent.futures.as_completed(futures):
            swcs[futures[future]] = future.result()
    graph = fetcher.cached("adjacencies.tar.gz", GRAPH_URL, GRAPH_SHA)
    data = build(fetcher, mappings, eligible_count, records, identifiers, swcs, graph)
    validate_dataset(data)
    blob = json_bytes(data)
    mapping_blob = json_bytes(mappings)
    dataset_filename = f"brain-{digest(blob)}.json"
    mapping_filename = f"annotation-map-{digest(mapping_blob)}.json"
    manifest = {"schema": MANIFEST_SCHEMA, "dataset": dataset_filename, "sha256": digest(blob), "byteLength": len(blob),
                "coordinateUnit": "µm", "sourceVersion": "hemibrain v1.2", "license": "CC BY 4.0", "licenseUrl": LICENSE_URL,
                "counts": data["meta"]["counts"], "sources": fetcher.receipts, "limitations": data["meta"]["limitations"],
                "annotationMapping": {"file": mapping_filename, "sha256": digest(mapping_blob), "count": len(mappings),
                                      "source": SYNAPSE_BASE + "by_id/", "format": "Neuroglancer sharded annotations; source/target cell relationships"},
                "attribution": data["meta"]["attribution"], "paper": data["meta"]["paper"]}
    # All network operations, parsing and validation finish before output changes.
    # Immutable references make the manifest replacement the publication point.
    # Never prune prior payloads here: in-flight clients may still reference them.
    atomic_write(args.out / mapping_filename, mapping_blob, mode=0o644)
    atomic_write(args.out / dataset_filename, blob, mode=0o644)
    atomic_write(args.out / "manifest.json", json_bytes(manifest), mode=0o644)
    print(json.dumps({"written": str(args.out / dataset_filename), "sha256": digest(blob), "bytes": len(blob), "counts": manifest["counts"]}))


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print(f"Could not complete the insect-brain dataset refresh: {error}", file=sys.stderr)
        sys.exit(1)
