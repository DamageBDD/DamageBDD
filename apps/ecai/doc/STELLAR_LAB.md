# ECAI Stellar — celestial navigation laboratory (STELLAR-001)

Research implementation, not operational navigation or certified flight software. It estimates **inertial-to-body attitude**, not absolute spacecraft position. No LLM, external compute provider, npm dependency, live sensor command, external catalogue fetch, or persistent account data.

## Start

Apply the accompanying unified patch at the DamageBDD repository root, then rebuild/restart the normal ECAI release. The patch registers `ecai_stellar_http` with the existing trails dispatch, adds the supervised `ecai_stellar_service` child, and mounts the lab inside the existing console. No new web listener, database, systemd unit or dependency is required. Use the actual node's existing ECAI URL plus `/dashboard#stellar-navigation` (Applications → Stellar navigation).

```sh
rebar3 eunit --module=ecai_stellar_tests
node --test apps/ecai/test/ecai_stellar_ui.test.mjs
```

Run the full test suite and verify a live HTTP experiment before publishing. The development container used to prepare this patch did not have Erlang/OTP or rebar3, and package retrieval was unavailable. The Erlang code and EUnit cases therefore require execution on the target installation. Node syntax checks and frontend unit/static wiring tests passed. The earlier JS reference implementation passed its own numerical tests; those numbers are **not** Erlang or native-ECAI benchmark results.

## Experiment workflow

1. Start with the 58 bright-star fixture (RA 85°, Dec −5°, roll 25°, FOV 100°, 30 arcsec per-axis noise, one false detection, seed 1). Compare sorted and linear scan; enable native curve buckets when the NIF probe succeeds.
2. Inspect the attitude estimate, residuals, true/false assignments and sky/sensor maps. The returned attitude matrix maps inertial vectors into the camera/body frame. The simulation defines the camera +Z boresight, +X east at zero roll, +Y north at zero roll. Angles are in degrees except explicit arcsecond fields.
3. Sweep noise using `trials` (1–8), `seed` (incremented per trial), and `noise_step_arcsec`. Change pose, FOV, false detections, detection limit, matching gates and the hypothesis cap. This first version uses the same attitude across a batch; use multiple requests for an attitude sweep. Compare index-build and solve times separately. Vary mode order between independent experiments to examine warm-up effects; the UI submits the modes in fixed checkbox order, the API accepts any ordering. Small sample p95 estimates use nearest rank, not a calibrated distribution.
4. Import a bright subset from HYG CSV or custom catalogue JSON. The browser only preprocesses rows, submits a bounded catalogue, and renders results; the backend performs all numerical simulation, candidate retrieval, attitude solving and metrics. For imported observations select the anonymous body-frame vector mode and paste a JSON array of unit vectors. Use one trial and provide an appropriate tolerance/noise estimate. Imported vectors have no truth IDs or ground-truth attitude metrics.
5. Export a JSON receipt and CSV trial table. Replay an existing receipt from the dashboard or API. Inspect raw evidence for matrices, exact observations, per-match angular residuals, counters, thresholds, catalogue, source/frame labels, and each mode's status.

## API

All three endpoints are public, sessionless and non-persistent. JSON-only POSTs use the existing same-origin policy (`ecai_flight_origin`), including same-origin Fetch Metadata behind a TLS-terminating proxy. Requests do not need an API token.

```sh
BASE=http://127.0.0.1:8080 # replace with your configured ECAI listener
curl -fsS "$BASE/ecai/stellar/info"
curl -fsS "$BASE/ecai/stellar/run" \
  -H 'Content-Type: application/json' \
  -d '{"modes":["sorted","scan","native"],"trials":3,"seed":42,"noise_arcsec":15,"noise_step_arcsec":15}' \
  > stellar-receipt.json
curl -fsS "$BASE/ecai/stellar/verify" \
  -H 'Content-Type: application/json' --data-binary @stellar-receipt.json
```

Use `GET /ecai/stellar/info` for the exact default option map and built-in catalogue. The `POST /ecai/stellar/run` request merges supplied fields over those defaults; unknown keys are rejected. `POST /ecai/stellar/verify` accepts the exported receipt including `evidence` and `sha256`.

| Option | Meaning / limit |
|---|---|
| `catalogue` | `bright`, `synthetic`, or `custom` |
| `synthetic_count` | 4–512 artificial Fibonacci sphere directions |
| `stars` | Custom JSON catalogue rows, 4–512 |
| `frame`, `source` | Required nonempty labels for custom catalogue; no implicit frame conversion |
| `observations` | Empty array selects simulation; 1–14 `[x,y,z]` vectors selects external observation mode; length within 1% of one, normalized by Erlang |
| `ra_deg`, `dec_deg`, `roll_deg` | Simulation boresight/roll, RA [0,360), Dec [−90,90], roll [−180,180] |
| `fov_deg` | Circular full FOV 5–170° |
| `noise_arcsec`, `noise_step_arcsec` | 0–1200 arcsec Gaussian sigma per tangent axis; total sweep also ≤1200 |
| `max_stars`, `outliers` | 4–14 true detections requested, 0–6 false detections; sum ≤14 |
| `seed`, `trials` | 1–2147483630; 1–8 (imported observations require exactly one) |
| `pair_tolerance_arcsec`, `fit_tolerance_arcsec` | 0 = automatic; otherwise up to 6000 arcsec |
| `min_matches` | 0 = automatic; otherwise 4–14 |
| `max_hypotheses` | 1–20000 per mode per trial; default 1500 |
| `success_arcsec` | 0.001–7200 arcsec threshold for classifying a simulated false lock |
| `modes` | Nonempty unique array of `sorted`, `scan`, `native`; native is skipped explicitly if unavailable |

Custom catalogue file example (array of rows, RA in degrees, not hours):

```json
[
  {"name":"A","ra_deg":0,"dec_deg":60,"mag":1},
  {"name":"B","ra_deg":90,"dec_deg":60,"mag":1},
  {"name":"C","ra_deg":180,"dec_deg":60,"mag":1},
  {"name":"D","ra_deg":270,"dec_deg":60,"mag":1}
]
```

This deliberately symmetric four-star synthetic fixture is useful for an ambiguity test (boresight Dec 90°, FOV 100°, no noise/outliers, four detections). It is not a real catalogue. Custom catalogue rows are numbered from **1** in supplied order; observations likewise. Truth ID 0 identifies a generated false detection. Imported observations never receive fabricated truth values. A result with `candidate:null` has no candidate; `ambiguous` and `incomplete` may retain a candidate for debugging only.

### Evidence

The response is `{evidence, sha256, timings, summary}`. Only `evidence` is checksummed; `timings` and `summary` are derived presentation/measurement data, not attested. The canonical encoding is domain-prefixed (`ECAI-STELLAR-EVIDENCE-V1` followed by NUL), recursively sorted binary map keys, type-tagged values, 32-bit big-endian lengths and IEEE-754 binary64 numbers (normalizes integral JSON numbers and signed zero so browser round trips do not invalidate receipts). SHA-256 is uppercase hexadecimal. `verify` first checks the supplied evidence checksum, then reruns the request and compares the recomputed evidence checksum. Exact replay depends on the engine version, OTP release, NIF availability, and consistent floating-point execution; platform or code changes can yield a mismatch. It is not a digital signature, trusted timestamp, proof of execution, or authentication of the astronomical catalogue.

## Mathematical methods

For RA α, Dec δ, s = (cosδ cosα, cosδ sinα, sinδ). A pair descriptor θ = atan2(||s₁ × s₂||, s₁ · s₂) is rotation-invariant. The reference index enumerates pairs with 2° < θ < 170° and sorts `(θ, id₁, id₂)` deterministically. Each anonymous observation pair is queried in descending separation, then both possible assignments are tested. All modes return exactly the same ordered candidates inside the closed tolerance interval when functioning correctly.

- **Scan:** checks every sorted catalogue pair.
- **Sorted:** binary lower/upper bounds on θ; returns the exact interval slice.
- **Native ECAI:** quantize angular descriptor into 0.25° bins, map the bin identifier with `ecai:hash_to_curve(<<"ECAI-STELLAR-ANGULAR-BIN-V1">>, <<Bin:32/signed-big>>)`. Use both coordinate binaries, counter, and original bin as a collision guard. The query enumerates every bin intersecting the angular tolerance, computes each native address, retrieves its bucket and rechecks the exact angle. Native lookup is an **experimental address-keyed range index**, not a demonstrated locality-preserving embedding or evidence of better asymptotic complexity. No silent SHA fallback. If the NIF probe fails, the native mode is skipped; if a later native call fails, the experiment fails explicitly.

TRIAD computes a proper rotation from a pair of inertial/body vectors. Greedy one-to-one assignment uses residual order. Two iterative SO(3) least-squares refinement passes update the rotation using normal equations from all assigned vectors. The solver sees no simulated truth labels or truth matrix; the evaluator uses them only afterwards. Automatic pair tolerance max(12″,5σ), fit tolerance max(15″,5σ), and minimum matches max(4, ceil(0.65 × observed count)). Hypotheses initially gate at three times fit tolerance; final verification gates at fit tolerance. Solutions are clustered within twice fit tolerance; alternatives with equal support and RMS within max(5″,σ) of the best are ambiguous. This is a reference heuristic, not a completeness guarantee over all rotations, nor a calibrated confidence probability. The 64-cluster and hypothesis caps return `incomplete` rather than an accepted lock. `false_lock` means a reported lock with any incorrect assigned ID or simulated attitude error above the supplied threshold. `attitude_error_arcsec` measures SO(3) geodesic separation of candidate and simulated truth, and differs from residual RMS. The dashboard labels unaccepted candidates explicitly.

Comparison counters count scan/filter angle tests or binary-search comparisons, bucket lookups, hypotheses and vector-pair checks. They are not equivalent CPU instructions. Wall-clock timing includes native address generation, excludes JSON transport, and is sensitive to scheduling and cache effects. Pair build cost is common to every mode; index build costs are measured independently. `agreement` compares full deterministic solver results excluding retrieval counters, not just the lock status. Compare recall and false locks, not only speed.

## Data and scale

- Built-in 58 stars copied from prior Stellar v1 fixture, approximate mean-of-date directions (2026-12-10) attributed to https://navmuseum.com/navigational-stars/ . SHA is converted into RA; the source fixture was not independently revalidated in this migration. This is not a precision astrometric release.
- Artificial catalogue uses a fixed Fibonacci sphere with deterministic artificial magnitudes. HYG import uses RA hours × 15, selects the brightest 512 or fewer exact-distinct directions, excludes the Sun, and leaves frame/epoch to the researcher. HYG by David Nash/Astronexus, https://github.com/astronexus/HYG-Database (CC BY-SA 4.0, https://creativecommons.org/licenses/by-sa/4.0/). No full external data is bundled. Retain catalogue provenance and applicable licensing when distributing imported datasets.
- The simulated catalogue generates and solves the observations: internal angular precision is not absolute astrometric accuracy. Proper motion, epoch/precession, aberration, parallax, image centroid extraction, camera distortion, time synchronization and independent ranging are not implemented. A Gaia-scale catalogue requires spherical neighbourhood selection, epoch-aware transforms, spatial sharding and independent validation instead of this O(N²) pair enumeration.

## Deployment boundary

The new app env entries default to `{stellar_demo_enabled, true}` and `{stellar_public_origin, undefined}`. Set the former false to disable the public API and supervised child on next startup. Set the latter to the exact public origin (`https://host[:port]`) to enforce a configured origin. Guest requests use no ambient authority, no persistent writes, no external spend. The body limit is 512 KiB with a four-second read budget. The service admits one monitored worker at a time, with a 25-second deadline and bounded worker heap; it limits starts to 12 per socket peer and 30 per node per minute. Busy/rate-limited requests return 429. A conservative preflight bounds three matching passes per hypothesis to 80M vector comparisons and scan pair comparisons to 50M. Reduce catalogue size, trials, modes or cap when rejected. Apply edge request/rate limits as well on public deployments; reverse-proxy clients may share a socket peer. No performance or security certification is implied.
