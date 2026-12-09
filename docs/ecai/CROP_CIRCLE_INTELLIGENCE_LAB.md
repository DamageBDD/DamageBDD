# ECAI Crop Circle Intelligence Lab

Public, browser-local research demo. Open **Applications → Crop Circle Intelligence** in the ECAI console, or serve `/static/crop-circle-lab.html` where the ECAI static directory is available. There is no server-side processing, corpus mutation, remote image fetching, authentication bypass, telemetry, wallet operation or token charge in this module. The enclosing dashboard's access policy remains unchanged. SHA-256 prefers Web Crypto and uses a tested local public-data SHA-256 fallback when Web Crypto is unavailable. Serve `.mjs` as `text/javascript` or another valid JavaScript MIME type.

## Experiment design

The built-in cases are **synthetic, hand-constructed motifs inspired by reported formations**, not photographic reconstructions or calibrated measurements. The 2026 season overview and individual reports are linked from the UI: https://temporarytemples.co.uk/project/crop-circles-2026-season-info ; https://www.cropcircleconnector.com/2026/roundway2/roundwayhill2026b.html ; https://temporarytemples.co.uk/project/fox-hill-2026 . Hackpen Hill is reported as a commissioned human-made pattern; its supplied tenfold rosette is an illustrative control, not its original design. The irregular null control samples a disk with a deterministic seeded generator. The uncertain anonymous August report is excluded.

- Model library: star polygons, rose-like radial patterns, torus projections and loop/connectivity pictograms. The thirteenfold star includes a stylized crescent; the 28-state model and specific windings are hypotheses chosen for the demo. The generating models for positive synthetic controls are present in the bank, so this is a closed-world self-consistency experiment, not a blind external benchmark.
- Observe: sample paths by arc length, remove a contiguous angular sector, rotate and perturb with seeded uniform noise; quantize to six decimal places. Upload a local photograph and trace feature centerlines, or extract a bright mask from a cropped high-contrast input. No automatic camera rectification, feature recognition or origin analysis is implied. The normalized center and scale are fixed; the fitter does not solve translation, scale, perspective or mirror transformations. Local image bytes are never uploaded or included in receipts.
- Fit: reserve every fifth point (ordered holdout); enumerate a finite template bank and rotations in 15-degree increments. Minimize mean squared nearest-neighbor distance from fitting observations to template samples, plus 0.45 times the trimmed reverse mean, plus a small descriptor-token penalty. Reverse trimming uses the supplied missing fraction for schematics and a fixed 60% for traces. This is a point-set fit; it does not prove connectivity, winding or graph isomorphism. Adjacent samples can correlate with the holdout: this is an internal reconstruction check, not an independent test dataset.
- Accept only if loss ≤ 0.0045, holdout RMS ≤ 0.08, model coverage within normalized distance 0.11 ≥ 38%, and best/runner-up gap ≥ 0.00012. These chosen, uncalibrated thresholds are for the demo. Scores are not probabilities. Dense curves can approximate unrelated geometry; no universal rejection guarantee is made. Coverage uses all observed points, not just the fitting split.
- The complex torus visualization is an independent 3D embedding of a winding trajectory. Its planar model is the projection down the torus axis; an arbitrary observed crossing does not establish its winding numbers or an elliptic-curve isomorphism. Noncoprime winding choices repeat a primitive trajectory.
- Exact finite field: `E(F19): y^2 = x^3 + 2`, `G=(4,3)`, order 13. Compute actual points using modular group addition and check membership, closure, count and unique states. The index diagram is circular placement of scalar indices, not an affine-coordinate plot. The toy example is separate from the image-fitting method.
- For supported fits, canonical model descriptors are hashed under a versioned domain separator; a public nonzero scalar is `1 + int(SHA256) mod (n-1)` and the identifier is the compressed secp256k1 point `[scalar]G`. This is not RFC 9380 hash-to-curve, a private key, a signature, encryption or invertible knowledge encoding. Point identity follows the fitted template ID, not its orientation or the input image. No geometric-nearness claim is made about hashes or ECC points. Abstention yields no model identifier. The actual descriptor and observed points remain in the receipt.

## Verification

Node.js 22 or compatible WebCrypto-capable Node runtime:

```sh
node --test apps/ecai/test/ecai_crop_lab_tests.mjs
node apps/ecai/tools/verify_crop_lab.mjs /path/to/ecai-crop-receipt.json
```

The verifier recomputes the candidate search, model selection, exact field checks, model identity and SHA-256 evidence digest, and compares the complete canonical receipt. Exit status is 0 only for an exact replay. It can be run as a CI/DamageBDD command acceptance check; no new Erlang BDD step definitions or live runner results are claimed. The receipt is an unsigned reproducibility record, not independently authenticated evidence. For cross-engine replay, v1 uses quantized coordinates and scores; different JavaScript math implementations near a rounding boundary may disagree and will fail closed. Do not treat a replay as proof of image authenticity or origin.

## Dashboard wiring

The installer adds the `crop-circle-lab` view in the existing ECAI console and the module stylesheet, lifecycle and refresh handlers. It is additive and uses the same static-module lifecycle as the insect, sensor-fusion and toroidal demos. It preserves unrelated cache-busting parameters. Dry-run first. If the expected anchors are missing or added files conflict, the installer stops before writing. There is no live Erlang release test in this package; inspect the changes, run the existing release checks and confirm `/static/*.mjs` content types on the deployed node.
