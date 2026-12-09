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

## World Atlas v2 (2026-12-09)

This section supersedes v1 case/model counts above. The world atlas adds 22 cases to the original six; 97 candidate models × 24 rotations = 2,328 tested orientations. Catalog and decoder data live in `apps/ecai/priv/static/js/ecai-crop-atlas.mjs`. The dashboard panel and public static route are unchanged. It initializes locally without API credentials, LLMs or runtime external requests. Select a thumbnail or grouped formation option; follow the source links to original photography or research and use local image tracing to acquire your own normalized points. Source images are not redistributed.

### Data ledger

Each case has a stable ID, source URL, region, date or period, evidence class, explanatory note and explicit schematic model. All geometry is generated in normalized coordinates, not geographic survey coordinates. Historical site names are contextual; the gallery is not a map or an invitation to visit private/protected sites. In particular the exact Swiss crop-circle location was withheld by the farmer and is not sought here.

| Cases | Documented observation / interpretation | Representation and boundary |
|---|---|---|
| Nazca spiral, trapezoid, hummingbird, monkey, spider (Peru) | [UNESCO](https://whc.unesco.org/en/list/700), [NASA](https://science.nasa.gov/earth/earth-observatory/nazca-lines-peru-5848/), [National Geographic](https://www.nationalgeographic.com/history/article/nasca-lines) | Five schematic trajectory models; no surveyed points or ancient cryptographic attribution. [2024 PNAS survey](https://doi.org/10.1073/pnas.2407652121) reported 303 newly identified figurative geoglyphs; this is a research reference, not an ingested corpus. |
| Pintados (Chile) | [UNESCO tentative listing](https://whc.unesco.org/en/tentativelists/6885/) documents stepped rhombuses among other figures | Stepped rhombus hypothesis |
| Acre (Brazil) | [UNESCO tentative listing](https://whc.unesco.org/en/tentativelists/5999) describes circle/square enclosures and connections | Enclosure model with illustrative paths |
| Ushtogay (Kazakhstan) | [Torgay survey](https://e-history.kz/en/e-resources/show/13156) reports 101 mounds in a square with diagonals | 101 synthetic mound centers, arranged with 18 points per side and interior diagonals plus a center; actual mound spacing is not measured |
| Wisad (Jordan) | [Antiquity](https://www.cambridge.org/core/journals/antiquity/article/abs/first-chronometric-results-for-works-of-the-old-men-late-prehistoric-wheels-near-wisad-pools-black-desert-jordan/E26D1FABBABAD9BC713C1A4DAD77F7D8) documents prehistoric wheels, often irregular | Idealized seven-spoke wheel; spoke count is not a reported fact |
| Boha (India) | [Oetheimer & Oetheimer, 2021](https://doi.org/10.1016/j.ara.2021.100290) report spiral and serpent-shaped patterns | Synthetic curves, no assumed age or purpose |
| Marree Man (Australia) | [NASA Landsat report](https://science.nasa.gov/earth/earth-observatory/marree-man-146061/) describes a figure noticed in 1998 | Stylized human silhouette |
| Zürcher Weinland (Switzerland, 2026), Journet (France, 2026), Ipuaçu (Brazil, 2025) | [Swiss report](https://temporarytemples.co.uk/project/zurcher-weinland-2026), [2026 archive](https://temporarytemples.co.uk/project/crop-circles-2026-season-info), [Brazilian report](https://rco.com.br/noticias/curiosidade/ets-ou-alguem-criativo-novo-desenho-no-trigo-aparece-em-ipuacu) | Double spiral, partial concentric rings (reported exhibition work), and braided ring; dimensions and wave counts chosen for the demo |
| Stonehenge (1996), Milk Hill (2001) | [Stonehenge Julia-like report](https://cropdecoder.com/formation/1996-07-07-stonehenge-wiltshire/), [Milk Hill archive](https://temporarytemples.co.uk/crop-circles/2001-crop-circles) | Reduced spiral-of-circles models; not measured Julia sets |
| Barbury Castle (2008), Crabwood (2002), Poirino (2011), Chilbolton (2001) | [Barbury archive](https://www.cropcirclearchives.co.uk/archives/2008/barbury/barbury2008a.html), [Crabwood field report](https://www.vigay.com/cropcircles/articles/alienface.html), [Poirino archive](https://www.cropcirclearchives.co.uk/archives/inter2011/italy/Poirino2011a.html), [Chilbolton archive](https://www.cropcirclearchives.co.uk/archives/2001/chilbolton2/chilbolton2001b.html) | Reported encodings with distinct data boundaries below. No extraterrestrial or other unusual origin established. |
| Chualar (USA, 2013) | [CNN report](https://www.fox13now.com/2014/01/06/crop-circle-no-it-wasnt-aliens-it-was-marketers), [CES reporting](https://www.boston.com/news/technology/2014/01/07/whats-new-at-2014-ces/) identify NVIDIA campaign and 192 in Braille | Positive human-made control, conventional reconstruction of numeric Braille |
| Arecibo (Puerto Rico, 1974) | [SETI](https://www.seti.org/research/seti-101/project-phoenix/arecibo/), [original paper](https://doi.org/10.1016/0019-1035%2875%2990116-5), [published transcription](https://en.wikipedia.org/wiki/Arecibo_message#Message_as_binary_string) (see also [OEIS A248747](https://oeis.org/A248747)) | 1,679 transcribed bits; not original received RF samples. |

### Explicit code experiments

The code lab is independent of geometric fitting. Editing a transcription requires a new decode; the decoder never repairs malformed symbols to make a message plausible. The displayed decode is an exact conversion under the chosen convention, not a claim about its author.

* **π** — reported rounded digits `3.141592654`, ten angular spans of 36 degrees per digit (four turns). The angles are generated from the reported reading, not measured from a photograph. Adjustable transcription rejects angles farther than 3 degrees from a valid digit.
* **Crabwood** — field report gives an ambiguous `10101010110` group. Strict printable eight-bit ASCII returns `?` and abstains, rather than truncating, guessing, or reducing modulo 256. Only this group is bundled; the full disc has not been digitized.
* **Poirino** — seven reported eight-bit groups decode to `EaEnki `, including the trailing space. Only byte conversion has been verified; the reported text itself does not establish authorship or the archive contributor's mythology.
* **Chualar** — conventional Braille numeric indicator and cells `3456 1 24 12` decode to 192. These are reconstructed from the reported value, not transcribed dots.
* **Arecibo** — factorization `1679 = 23 × 73`. Switch columns between divisors to inspect competing rasters. Exact comparison to the bundled published transcription gives zero differences. Factorization alone does not establish intended semantic content.
* **Chilbolton** — the supplied demonstration is a synthetic Arecibo variant with 29 bits inverted, not a transcription of the field. At 23 columns added bits are amber and removed bits red. Paste your own digitized binary matrix to compare with the reference. The original 1974 radio message could not have reached M13 and been answered by 2001.

### Verification, compatibility and limits

Geometry receipts use `crop-lab-v2` and bind the catalog date, case ID, evidence status, notes and source links. v1 receipts retain exact replay with the original 55-model bank. Model identifiers are versioned (v2 points differ from v1 points even for the same named model). The geometry bank now deliberately abstains on raster identity: coarse point sets cannot reliably distinguish small bit changes. It still displays the best candidate and residual for exploration. Code receipts use `crop-code-v1` and hash the explicit convention, input, result and provenance. They can be exported separately and replayed through the existing Import receipt control or CLI:

```sh
node --test apps/ecai/test/ecai_crop_lab_tests.mjs apps/ecai/test/ecai_crop_atlas_tests.mjs apps/ecai/test/ecai_sensor_fusion_tests.mjs
node apps/ecai/tools/verify_crop_lab.mjs path/to/evidence.json
```

Source links are references, not immutable copies of remote pages. Evidence hashing establishes repeatable analysis of the bundled or locally entered bytes, not correctness of the transcription, permission to redistribute imagery, or provenance of a field artifact. Template-bank fitting on synthetic observations that were generated using those templates is a controlled software test, not independent archaeological validation or a discovery of a cipher. Live release integration and real survey-coordinate reconstruction are outside the current validation.
