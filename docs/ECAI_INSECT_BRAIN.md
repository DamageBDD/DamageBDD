# ECAI Insect Brain demo

The dashboard now includes **Applications → Insect brain**, marked **Demo**, at
`/dashboard#insect-brain`. It combines measured Drosophila hemibrain anatomy,
an illustrative fly navigation controller, and an exactly checked finite-field
heading representation. It is a public, browser-only application.

## Start and explore

Opening the panel automatically loads its JavaScript, fetches the bundled data,
checks the dataset, and starts the demonstration. No account, API key, upstream
dataset service, or manual initialization is required. Reduced-motion users
start with playback and automatic orbit paused.

- Orbit and zoom the anatomy; use arrow keys, plus/minus, and Home for camera control.
- Inspect five reconstructed arbors and toggle synapses, arbors, connections, and modeled signals.
- Change rendering quality or expand the anatomy and behavior views.
- Try odor-guided foraging, visual orientation, and path integration.
- Adjust odor strength, heading cue, and landmark visibility; reset with a chosen seed.
- Pause, change playback speed, verify the recorded run, or export its evidence JSON.
- Open **Data & model** for attribution, dataset identity, and scientific scope.

The renderer uses locally vendored **Three.js r180** and WebGL 2. No CDN is
required. A Canvas 2D projection keeps the demonstration usable without WebGL;
unsupported connection/signal layers and orbit are disabled in that mode.
Animation pauses when the panel or browser tab is hidden. GPU resources and
listeners are disposed on page exit. Failed module or data loads have retry controls.

## Included anatomy

| Display layer | Included snapshot |
| --- | --- |
| Selected neurons | 219 traced neurons |
| Directed connections | 1,328 neuron-pair edges, weighted by 18,062 anatomical synapses |
| Spatial context | 10,025 sampled synaptic pairs / 20,050 pre- and postsynaptic sites |
| Detailed arbors | Five DA1 projection-neuron skeletons / 23,221 skeleton points |

The graph and spatial sample come from Janelia hemibrain v1.2. The five NAVis
morphologies have separately pinned source hashes; their exact upstream
hemibrain revision is not specified. Coordinates are converted to micrometers.
Node positions are sampled-site centroids or mean skeleton coordinates, not
soma estimates. The connection lines join display reference positions, not
reconstructed axon trajectories. Synaptic sites are not additional neurons.

Source links, CC BY 4.0 attribution, source/output hashes, selection rules, and
transformations are retained in
[`data/insect-brain/README.md`](../apps/ecai/priv/static/data/insect-brain/README.md)
and the adjacent `manifest.json`. Preserve these when redistributing the demo.

## Installation and asset delivery

Apply the supplied patch from the DamageBDD repository root, or copy the
changed-file bundle while preserving its relative paths. Deploy the updated
dashboard template and console JavaScript together with the new CSS, browser
modules, `priv/static/vendor/three-r180/`, and `priv/static/data/insect-brain/`.
The existing `/static/` route serves them. There are no Erlang module changes,
new API routes, BEAM compilation requirements, or server-side simulation jobs.
For a packaged release, include these assets in the release's served `ecai/priv`
directory using the normal deployment process.

The browser fetches `manifest.json` and its exact `brain-<sha256>.json` file from
the same origin. It checks byte length, SHA-256, schema, coordinates, IDs,
connection references, and morphology parents before rendering. Requests are
bounded; oversized or corrupt responses fail visibly. A matching hash checks
integrity against this manifest, not an independently signed provenance claim.

The updater writes immutable payloads first and atomically replaces the manifest
last. Retain older payloads while existing clients may still use them. The
dashboard never performs the upstream maintenance download during startup.

## Preview and refresh

Run these commands from the repository root. The preview and updater use the
Python standard library; Python 3.9 or newer is sufficient.

```sh
python3 apps/ecai/scripts/preview_insect_brain.py --port 8765
```

Open `http://127.0.0.1:8765/`. This serves the packaged standalone demo rather
than a complete Erlang dashboard. Its modules and dataset remain local assets.

The delivered single-file HTML preview embeds the same renderer, styles, and
integrity-checked anatomy. Open it directly in a browser; it makes no external
runtime requests. To rebuild it, provide esbuild 0.25.12 as developer tooling:

```sh
python3 apps/ecai/scripts/build_insect_brain_preview.py \
  --esbuild /path/to/esbuild --output /path/to/ecai-insect-demo.html
```

Production continues to serve the original modules and immutable data files;
it needs neither a bundler nor npm packages installed on the node.

```sh
python3 apps/ecai/scripts/fetch_insect_brain_data.py --verify-only
python3 apps/ecai/scripts/fetch_insect_brain_data.py
```

The first command checks the bundled files offline. The second rebuilds from
pinned upstream sources, caching approximately 46 MB of adjacency data plus
smaller sources. Source/hash/validation failures preserve the current manifest.
Use `--mapping-file` to reuse the bundled annotation mapping; see the data README.

## Model and evidence boundary

The finite-field compass uses `y² = x³ + 7 (mod 359)`, generator `G = (5,173)`,
and a subgroup of exactly 360 elements. Heading bin `k` maps to `P = [k]G`.
Each step checks membership, `P_next = P_previous + [delta]G`, and agreement
with direct scalar multiplication. This is a small demonstration curve, not a
cryptographic security claim; ordinary modular arithmetic also represents a compass.

The controller advances at a fixed 60 Hz with a seeded generator. Its ordinary
floating-point motion is rounded to nine decimals; only the finite-field compass
arithmetic is exact. Exported evidence records inputs, states, configuration,
scope, dataset references, and a SHA-256 integrity digest. Replay reconstructs
the declared model and checks recorded transitions; it does not verify biology.

History is bounded to 7,200 steps, or 120 seconds of simulated time. On rollover,
the next segment starts from an explicit checkpoint; the live demo continues.
Replay verifies that retained segment from its declared checkpoint, not an
unrecorded earlier history. The digest is not a signature or independent attestation.

Anatomy does not determine electrical dynamics. Displayed activity, navigation,
and signal pulses are illustrative. This implementation does not emulate a full
insect brain, execute native ECAI retrieval, or run distributed DamageBDD jobs.

## Verification commands

```sh
node --test apps/ecai/test/insect_brain/model.test.mjs apps/ecai/test/insect_brain/data.test.mjs
python3 apps/ecai/test/insect_brain/test_browser.py
```

The browser suite requires Python Playwright and Chromium; set `CHROMIUM` to a
browser executable if it is not discovered automatically. It uses a local
dashboard fixture and mocked existing APIs, with no live account or upstream
data access. Model tests cover exact group operations, deterministic replay,
tampered evidence, stimulus responses, and history bounds. Data tests exercise
the production loader's integrity, schema, and bounded-fetch rejection paths.
These commands do not publish or deploy the application.
