# ECAI sensor fusion and terrain navigation demo

Open **Applications → Sensor fusion & navigation** at `/dashboard#sensor-fusion`.
A separate page is available at `/static/sensor-fusion.html`.
The demo is public, sessionless and entirely browser-local. It sends no device
commands and needs no new Erlang process, route, dependency or backend setting.
Use HTTPS or localhost for Web Crypto. Current Chromium, Firefox or Safari with
ECDSA P-256 support is required. Node.js 22+ runs the tests and receipt checker.

## A quick demonstration

1. Let the rover move through the isometric 32 × 20 terrain map. The planned
   path starts at the **fused** position, never at simulation ground truth.
2. Select **GNSS drift**: a correctly signed but displaced estimate is excluded.
3. Select **Tampered vision**: editing a payload after signing fails verification.
4. Select **Sensor disagreement**: equal three-sensor clusters cause abstention;
   the navigation layer withholds movement until a usable pose returns.
5. Restore healthy sensors and select **Rockfall** or **Flooded crossing**.
   Route search incorporates the changed terrain. If an event covers the current
   pose, the model stops rather than teleporting the rover out of danger.
6. Select **No safe corridor** to observe an explicit no-route result.
7. Change the destination by clicking a tile or using the goal column/row fields.
   Blocked goals remain visible as a stop state. Use Reset mission to start over.
8. Pause, replay the captured evidence, export JSON, then verify it in another
   browser session or with the command below. Replaying a faulted receipt succeeds
   when it reproduces the same rejection and navigation decision.

```sh
node --test apps/ecai/test/ecai_sensor_fusion_tests.mjs
node apps/ecai/tools/verify_sensor_fusion.mjs EVIDENCE.json
```

## Fusion contract

- Seed 42, fixed 500 ms simulation clock, integer centimetre coordinates.
- Six preprocessed common-frame position observations: GNSS, IMU, LiDAR scan
  matching, UWB ranging, wheel odometry and visual odometry. These are synthetic
  estimates, not raw camera, IMU or point-cloud fusion.
- Each source has its own temporary P-256 ECDSA key. Private keys are
  non-extractable and remain in browser memory; receipts contain public keys only.
- Gate on signature, one reading per source, run/sequence identity, a maximum
  future offset of 100 ms and maximum age of 1500 ms.
- Enumerate at most 64 subsets. Select the **unique largest** subset whose every
  pair lies within the configured agreement radius (default 180 cm). Require three
  sources. Ties and insufficient evidence produce no pose.
- Fuse with fixed integer weights: GNSS 1, IMU 2, LiDAR 4, UWB 3, wheel 3,
  vision 3. Round the weighted coordinate mean to centimetres. These illustrative
  weights are not calibrated confidence estimates or a covariance model.
- Truth is kept solely for simulated observations, simulated motion and error
  measurements. It is excluded from fusion and route selection.

## Terrain and navigation contract

The known synthetic map has 640 cells, each 2 m wide, with integer elevation,
roughness and occupancy. It is a fixture, not terrain inferred from sensor data.
The fused pose places the rover in that map. Four-neighbour Dijkstra search is
bounded by the grid size and uses stable row-major tie breaking.

Water and obstacles are blocked. A one-cell square clearance excludes their
neighbours and map borders. Roughness above 85/100 is blocked. Adjacent-cell
height change must fit the selected slope percentage. Route objectives use:

| Objective | Cost per adjacent step |
| --- | --- |
| Shortest feasible | 100 |
| Balanced | 100 + 2 × destination roughness + positive elevation change in cm |
| Smooth | 100 + 5 × destination roughness + positive elevation change in cm |

The selected route minimizes that declared discrete cost. The path checker
recalculates endpoints, traversability, adjacency, slope, distance and cost,
separately from search state. Search and checker share geometry helpers; this is
not a claim of independently implemented safety certification. Route distance is
centre-to-centre grid distance, not remaining continuous trajectory length.

Rover motion is a simple kinematic simulation: at most 50 cm per step, reduced
to 28 cm on rough terrain. It rechecks occupancy before moving. This model omits
vehicle dynamics, orientation, braking distance, sensor covariance, continuous
collision geometry, unknown terrain and SLAM. Reaching the goal means reaching
its cell according to the fused pose. No hardware actuation API exists.

## Evidence and integration boundaries

Each receipt captures the signed frame, public keys, fusion policy and outcome,
terrain snapshot, goal, navigation policy and route. Canonical JSON permits only
safe integers, strings, booleans, null, arrays and plain objects. SHA-256 binds the
serialized snapshot. Replay verifies signatures, regenerates fusion and search,
compares decisions and checks the resulting path. Input files are limited to 2 MB.

The public keys supplied inside a receipt are not independently trusted hardware
identities. A party can construct another self-consistent demo receipt. Signatures
detect message changes relative to the supplied keys; they do not prove the
truth of a measurement or prevent coordinated dishonest sensors. ECDSA is not
post-quantum cryptography. See the [Web Crypto ECDSA specification](https://www.w3.org/TR/webcrypto-1/#ecdsa).

This is a deterministic reference implementation hosted in the ECAI dashboard.
It does not invoke native ECAI indexing/retrieval, an LLM or the DamageBDD backend.
Production adapters can replace the synthetic observation generator and terrain
fixture while preserving their explicit input contracts. Real device trust roots,
clock synchronization, sensor calibration, independent safety validation and a
separate control boundary would be required before using real robot inputs.

The controller starts only when its panel is visible, stops its timer when hidden
or on pagehide, and supports bfcache restoration. Configuration changes invalidate
in-flight results before fresh evidence can be exported. Only the newest 60 error
samples and the current receipt are kept in memory.
