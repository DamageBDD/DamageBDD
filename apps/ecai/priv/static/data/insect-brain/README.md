# Insect-brain demo data

This snapshot contains real anatomical data from the **Janelia Drosophila
hemibrain**, with a small set of detailed neuron morphologies distributed by
NAVis. The dashboard's activity model and ECAI state visualization are separate
from these anatomical observations.

## Included data

| Layer | Contents | Meaning |
| --- | --- | --- |
| Neuron graph | 219 traced neurons and 1,328 directed edges | A selected subgraph of the v1.2 traced-neuron connection table. Edge weights are synapse counts; their sum is 18,062. |
| Context cloud | 10,025 synaptic pairs, 20,050 pre/post endpoints | The original coarse spatial sample covering the hemibrain volume. These are synaptic sites, **not** 20,050 neurons. Sites are not deduplicated. |
| Morphologies | Five DA1 olfactory projection neurons, 23,221 skeleton points | Actual reconstructed neuron trees, comprising 23,215 parent-child segments. Tree segments are parts of a neuron, not synapses between neurons. |

All coordinates are in **micrometers**, converted from native hemibrain
isotropic 8 nm voxels by multiplying by `0.008`. No artificial points or
connections are added to the anatomical data.

The spatial source's single `spatial0` tile covers its entire hemibrain volume:
`grid_shape = [1,1,1]`, `chunk_size = [34418,30604,39628]` in source voxels.
It is a level-of-detail sample, not a statistically representative neuron
sample. The hemibrain itself covers part of the central brain; this is not a
complete adult fly brain dataset.

## Neuron selection and positions

The loader takes 256 evenly spaced entries among the 8,090 spatial annotations
whose pre- and postsynaptic confidence scores are both at least 0.5. Their
original presynaptic and postsynaptic cell IDs are resolved using Neuroglancer's
public sharded `by_id` index. It retains IDs present in the v1.2 traced-neuron
table, then adds the five detailed morphology examples.

For the sampled neurons, `x`, `y`, and `z` are the centroid of that neuron's
**sampled synaptic coordinates**. For the five detailed morphologies, the
position is the mean of the skeleton's points. These are display reference
positions, **not soma locations**. Each node declares `positionKind` and
`sampleSiteCount`.

The displayed region is the primary ROI with the greatest summed incoming and
outgoing synapse count in the full source ROI table, excluding `NotPrimary`.
It describes a dominant synaptic region, not an exclusive anatomical boundary.

All directed connections between the selected traced neurons are retained from
the complete v1.2 traced connection table. That source table contains 21,739
neurons, 3,550,403 neuron-pair edges, and 14,329,229 synapses. These source totals
must not be presented as the number of neurons or edges simulated by the demo.

## Files and schema

- `brain-<sha256>.json`: `ecai.insect-brain.v1`; authoritative anatomy, counts,
  provenance, and limitations in one document. Its full 64-character SHA-256 is
  part of the filename; load the exact name in `manifest.dataset`.
- `manifest.json`: source URLs and SHA-256 receipts, output SHA-256 and byte
  length, counts, and attribution.
- `annotation-map-<sha256>.json`: the 256 selected spatial indices, exact
  annotation IDs, and their original source/target neuron IDs. The manifest's
  `annotationMapping.file` provides the exact name and matching content hash.

```text
nodes: [{id, x, y, z, region, type, instance, positionKind, sampleSiteCount}]
edges: [{source, target, weight}]
morphologies: [{id, type, region, somaIndex, points: [[x,y,z,parentIndex], ...]}]
synapses: {points: [[preX,preY,preZ,postX,postY,postZ], ...],
           confidence: [[preConfidence,postConfidence], ...], ids: [string, ...]}
```

IDs are strings to preserve exact identifiers in JavaScript. Morphology parent
indices are zero-based; `-1` denotes a root. A null `somaIndex` means no soma was
annotated in that SWC. The cloud's `points`, `confidence`, and `ids` arrays share
the same order.

## Sources and attribution

Anatomical data: **CC BY 4.0**, as stated by the
[HHMI Janelia FlyEM hemibrain project](https://www.janelia.org/project-team/flyem/hemibrain/).
Retain this attribution, the source links, and notice of these transformations
when sharing the derived snapshot.

**Scheffer, L. K. et al. (2020).** *A connectome and analysis of the adult
Drosophila central brain.* eLife 9:e57443.
[DOI: 10.7554/eLife.57443](https://doi.org/10.7554/eLife.57443).
Data produced by HHMI Janelia FlyEM and collaborators.

Primary release and source locations:

- [Hemibrain v1.2 release](https://dvid.io/blog/release-v1.2/).
- [v1.2 traced adjacency export](https://storage.googleapis.com/hemibrain/v1.2/exported-traced-adjacencies-v1.2.tar.gz?generation=1608664696223156).
- [v1.2 Neuroglancer synapse metadata](https://storage.googleapis.com/neuroglancer-janelia-flyem-hemibrain/v1.2/synapses/info).
- [Pinned coarse spatial sample](https://storage.googleapis.com/neuroglancer-janelia-flyem-hemibrain/v1.2/synapses/spatial0/0_0_0?generation=1607813535801636).
- [NAVis example-data origin](https://github.com/navis-org/navis/blob/ce0919b0f8ed4f36c7adfb1709829a1cd8c59c2d/navis/data/readme.md).
- [NAVis neuron types and coordinate units](https://navis-org.github.io/navis/stable/generated/gallery/tutorial_basic_01_neurons/).
- [Neuroglancer annotation format](https://github.com/google/neuroglancer/blob/master/src/datasource/precomputed/annotations.md).
- [Neuroglancer sharded format](https://github.com/google/neuroglancer/blob/master/src/datasource/precomputed/sharded.md).
- [CC BY 4.0 license](https://creativecommons.org/licenses/by/4.0/).

The five morphology files are distributed by NAVis / Philipp Schlegel and
represent DA1 olfactory projection neurons from the Janelia hemibrain. They are
pinned to NAVis commit `ce0919b0f8ed4f36c7adfb1709829a1cd8c59c2d`, with separate
SHA-256 receipts. Their exact upstream hemibrain revision is not explicitly
specified in the example-data documentation. Their documented coordinate frame
is compatible with the v1.2 synapse cloud, but this should not be interpreted as
a claim that the source revisions are identical. No NAVis program code is
embedded in the browser or required by the fetch script.

Adaptations: deterministic sampling, neuron-ID lookup, traced-neuron filtering,
subgraph extraction, coordinate conversion, coordinate rounding, and conversion
of SWC parent IDs to zero-based array indices.

## Refresh and verification

Run from the repository root with Python 3.9 or newer:

```sh
python3 apps/ecai/scripts/fetch_insect_brain_data.py
python3 apps/ecai/scripts/fetch_insect_brain_data.py --verify-only
```

The script uses the Python standard library only. It caches source downloads,
checks pinned hashes, bounds individual requests and the refresh deadline, and
validates IDs, coordinates, and morphology parents. The graph export is about
46 MB; by-ID lookup adds small ranged requests. This maintenance work happens
outside the dashboard's startup path. The checked-in content-addressed anatomy
file makes browser initialization self-contained.

To rebuild using the preserved annotation mapping, supply `--mapping-file`
with the path to the file named by `manifest.json`'s `annotationMapping.file`.
This skips the sharded annotation lookup while retaining the same validated
deterministic selection.

All downloads and validation finish before publication. The script writes the
content-addressed anatomy and mapping files first, then atomically replaces
`manifest.json` last. That manifest replacement is the publication point.
Every reader therefore receives either the previous manifest with its previous
immutable payload, or the new manifest with its already written payload.

The script keeps prior content-addressed files so in-flight readers remain
valid. It never deletes old payloads during a refresh. The repository contains
only the current snapshot; a deployment updating a live served directory should
retain older payloads until existing clients have finished. Static output files
are mode `0644`, so a separate web-server account can read them; cache files
remain private. Source, checksum, validation, or pre-publication write failures
leave the existing manifest and its referenced dataset usable.

## Scientific boundary

Anatomical adjacency does not establish neuronal dynamics. Synapse counts are
not measured electrical strengths, and this snapshot contains no validated
neurotransmitter signs, conduction delays, plasticity parameters, or neural
recordings. Demo pulses, stimulus responses, phase changes, and ECAI mappings
are illustrative computations. Their visual quality is not evidence of a
faithful living insect-brain simulation.
