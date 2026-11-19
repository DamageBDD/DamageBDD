# ECAI Flight Routing v3 — global traffic + route recovery

**v3 change:** provider settings now live in **Settings → External services**
(`/dashboard#external-services`). OpenSky credentials use the existing encrypted
DamageBDD vault. Live configuration replaces the previous environment-variable
setup. This upgrade does not rework the existing AI/compute provider registries.
See [External Services](EXTERNAL_SERVICES.md) for migration, precedence,
secret lifecycle and application-configuration examples. Traffic baselines and
source notes are carried forward unchanged from v2, not newly fetched by v3.


A public dashboard with two deliberately separate workspaces:

- **Global traffic:** dated, sourced worldwide activity context and an optional,
  read-only OpenSky observation layer. No fabricated live aircraft.
- **Route recovery lab:** the original six-flight synthetic ECAI catalogue,
  closure/rerouting scenarios and independently replayable receipts.

The heading, panels, controls and tables now use the host dashboard's paired
`--theme-*` tokens instead of hard-coded light surfaces. Standalone previews
include a dark/light selector. This update also corrects same-origin handling
for TLS-terminating reverse proxies on these public, sessionless endpoints.

Installs under **Applications → Flight routing**, `/dashboard#flight-routing`,
and `/static/flight-routing.html`. The public live-data cache is OFF by default;
see `docs/ecai/FLIGHT_TRAFFIC.md` before enabling it.

**Not operational flight planning or dispatch.** The recovery fleet, corridor
network, manifests, fuel, runway requirements, capacity and time limits remain
invented. Real observations are not inputs to that synthetic routing engine.
There is no aircraft-command, flight-filing, payment or dispatch endpoint.

## Traffic numbers included

The bundled context, retrieved 14 November 2026, records Airportia's seven-day
average to **12 November 2026**: **100,381 tracked flights/day**, comprising
**35,144 international** and **65,237 domestic**. These are tracked scheduled
commercial flights, including tracked cargo, not all flight activity and not
simultaneously airborne aircraft. The file is a dated baseline, not an auto-updating
statistics feed. Preserve attribution and update its dates when refreshing it.

A separate IATA June 2026 forecast of 38.7 million annual flights is displayed as
approximately **106,000/day**, calculated as 38,700,000 / 365 and rounded to the
nearest thousand. It is annual-average forecast context, not a live counter.
The two datasets have different scope and periods and are not added together.

The live airborne metric is computed only from a permitted provider snapshot.
With no feed it reads “—”; a genuine empty snapshot reads zero. Provider coverage
is incomplete and is never labelled the total number of aircraft worldwide.
See `docs/ecai/FLIGHT_TRAFFIC_SOURCES.md` for exact sources and attribution.

## Install into your checkout

This is an additive integration bundle, not a wholesale replacement of an ECAI
archive. No current ECAI archive was attached to this request. Integration was
exercised against the recoverable older ECAI source; the installer checks current
anchors and refuses an ambiguous layout before writing anything.

```sh
unzip ecai-flight-routing-v3.zip
cd ecai-flight-routing-v3
python3 install.py /path/to/DamageBDD --dry-run
python3 install.py /path/to/DamageBDD
cd /path/to/DamageBDD
rebar3 compile
rebar3 eunit --module=ecai_flight_tests
rebar3 eunit --module=ecai_flight_traffic_tests
rebar3 eunit --module=ecai_external_services_tests
rebar3 eunit --module=ecai_external_services_http_tests
```

Restart the application using your normal release/service procedure to register
the HTTP handler and supervised service. Then open `/dashboard#external-services` to configure the feed, or
`/dashboard#flight-routing` for the public demo.
Restarting only a browser does not load new Erlang modules/routes.

The installer changes four existing files: `ecai_app.erl`, `ecai_sup.erl`,
`ecai-console.js`, and `ecai_console.mustache`. It preserves unrelated contents,
reuses an existing Applications group when recognised, adds one otherwise,
bypasses wallet-only gating only for this synthetic view, and invalidates the
console module's asset URL. It does not modify the logistics application.

All integration anchors and add-on conflicts are preflighted. Existing changed
files are backed up under `.ecai-flight-backups/<UTC timestamp>/`; its manifest
identifies newly created files. A second identical installation is a no-op.
Do not commit that backup directory. Known unmodified v1/v2 add-on files and the embedded console panel are upgraded
using bundled SHA-256 fingerprints. Locally changed add-on files or panel content
are refused rather than silently overwritten. Keep the entire extracted bundle,
including its `upgrade` directory, next to `install.py`. Review the diff before deploying.

### Configuration

The synthetic demo remains public. Only managed node administrators can access
**Settings → External services**. Its node-wide OpenSky connection is disabled by
default. Enable it, confirm permission, choose OAuth2, enter the client ID and
store the client secret using the write-only field. Save applies the configuration
without restarting the service after the initial installation restart.

Startup defaults may be supplied in `ecai.external_services` inside `sys.config`.
The complete example is `apps/ecai/priv/config/external_services.example.config`.
Saved dashboard revisions take precedence. Secrets are vault references, never
plaintext settings. Configure Public origin in the same page when required.
The v2 environment switches and standalone traffic config keys are no longer read.
A previously environment-only feed stays disabled until migrated.

The existing `{flight_demo_enabled, true | false}` application setting still
controls whether the flight application is supervised. It is unrelated to OS
provider environment variables. The standalone Python preview stays disconnected;
production provider settings belong to the native ECAI registry.

## Run the local visual preview

The preview uses the independently written **Python reference engine**, not the
Erlang service or native ECAI NIF. It labels that distinction in the page and in
every exported report. It requires Python 3.10+ and no third-party packages.

```sh
cd ecai-flight-routing-v3
python3 preview/server.py --port 8765
```

Open `http://127.0.0.1:8765`. The server binds only to localhost. This preview is
not the deployment server and should not be exposed publicly.

## Demonstrate it

Start on **Global traffic** for source context; enable the feed only after the
permission and credential setup below. Switch to **Route recovery lab** to
exercise ECAI proposals.

Choose **Coastal storm**, inspect ECA101 and compare the scheduled
`WST → CTR → CST → SYD` with the selected `WST → CTR → CBR → SYD`.
The scheduled path takes 125 modelled minutes but uses a closed corridor.
The proposal takes 140 modelled minutes and satisfies this fixture's constraints.
The reference scenario has two feasible scheduled paths and six feasible
proposals; that is a comparison with a frozen schedule, not a benchmark against
another routing algorithm or evidence of real-world losses averted.

Select **Sydney closure** to see alternate landing proposals that do not claim
to reach Sydney. Select **Tracking feed stale**, **Fuel envelope failure**, or
**No reachable landing airport** to see explicit blocked outcomes.

Click a corridor or airport—or use the closure selector—to toggle conditions.
The objective chooses remaining time or modelled fuel. T0–T3 select independent
fictional positions along the original scheduled track. They are not elapsed
clock times and do not simulate execution of a previously proposed reroute.
The moving-aircraft projection is visual only and does not alter the snapshot.

## What ECAI does here

1. The native router builds a bounded catalogue of simple paths (at most six
   legs, a 10,000-expansion budget per endpoint pair).
2. A catalogue identity covers the entire static topology, policy, revision and
   endpoint pair. When available, `ecai:hash_to_curve/2` supplies the existing
   project's native curve mapping, with domain `ECAI-FLIGHT-INDEX-V1`.
3. The catalogue is looked up using the encoded point identity, with a SHA-256
   collision guard. The snapshot identity also binds the exact scenario state.
4. For each request, the retrieved paths are assessed against the current
   synthetic closures, fuel plus reserve, runway requirement, remaining-time
   envelope, tracking freshness and planning-wave capacity.
5. Flights are allocated deterministically by `(priority, flight ID)`. The
   intended destination is preferred to alternates. Feasible candidates are
   ordered by time/fuel or fuel/time, then by route edge IDs. Only the selected
   candidate reserves capacity; the UI alternatives are not reservations.
6. The receipt records the exact request, snapshot digest and semantic results.
   Verification recomputes them; it never trusts the supplied “feasible” flags.

The native mapping is the project's existing Curve25519 affine-point indexing
API; this bundle does not relabel it as an RFC 9380 suite, a pairing, a signature,
a secret key, a quantum-resistant primitive or a safety/optimality proof.
Curve geometry is not used as an aviation distance metric. Graph search still
constructs the candidate catalogue. No advantage over conventional routing
algorithms is claimed without a controlled benchmark.

When the NIF is unavailable, the Erlang service explicitly reports
`sha256_fallback`; it does not claim curve execution. A native-mode failure during
evaluation fails the request rather than silently changing modes. The catalogue
is rebuilt at service startup; the exact-result cache is bounded to 64 fixed
synthetic snapshots and is never a cache of live flight state.

## API

| Method | Path | Behaviour |
|---|---|---|
| GET | `/ecai/flights/demo` | Fixture and actual backend indexing mode |
| GET | `/ecai/flights/traffic` | Shared read-only cache, source timestamp and freshness |
| POST | `/ecai/flights/plan` | Validate declared options and compute proposals |
| POST | `/ecai/flights/verify` | Exact replay of a receipt object |

Example request:

```json
{"scenario":"storm","objective":"time","tick":0}
```

Optional overrides: `closed_edges`, `closed_airports`, `congestion`,
`stale_tracking`, `tight_fuel`. Overrides replace the corresponding preset
values. IDs must be present in the packaged fixture. Unknown fields, arbitrary
URLs, external graphs, numeric booleans and out-of-range snapshots are rejected.
No user-input string is converted to an Erlang atom.

The native service allows 120 evaluation/verification requests per minute per
node and 60 per socket peer, with a bounded peer map. Proxy clients may share a
peer limit; configure edge limits accordingly. JSON bodies are capped at 128 KiB
with a bounded read time. Cross-origin browser requests are rejected; no CORS
credentials or cross-site cookies are needed. There is no anonymous operational
control plane hidden behind the demo.

## Independent verification and native parity

Export a receipt in the UI, then run the separate Python implementation:

```sh
python3 scripts/verify_flight_receipt.py /path/to/ecai-flight-storm-t0.json
```

This rebuilds the fixture snapshot, independently enumerates bounded paths,
rechecks the constraints/allocation and compares every semantic output. Updating
a forged result's digest does not make it valid. The independent verifier does
not authenticate an ECAI curve point, sign a report or establish sensor truth.

To cross-check the actual compiled Erlang service logic against Python:

```sh
# From the installed repository root, after compilation and EUnit:
escript scripts/ecai_flight_parity.escript flight-native-corpus.json
python3 scripts/verify_flight_corpus.py flight-native-corpus.json

# Require the real project NIF rather than permitting the explicit fallback:
escript scripts/ecai_flight_parity.escript --native flight-native-corpus.json
python3 scripts/verify_flight_corpus.py flight-native-corpus.json
```

The corpus covers 7 scenarios × 2 objectives × 4 snapshots = 56 cases. This parity
check was **not run in the build environment**, which did not have Erlang/rebar3.
It is supplied as a deployment gate, not represented as an already-passing test.

### Portable receipt encoding

Digest = SHA-256(`ECAI-FLIGHT-CANONICAL-V1`, NUL, canonical value), uppercase hex.
Null is `n`; true/false are `t`/`f`; integers are `i<base10>;`; UTF-8 strings are
`s<byte length>:<bytes>`; arrays are `[` + encoded elements + `]`; maps are `{` +
encoded key/value pairs in UTF-8 key-byte order + `}`. Map keys are strings.
Floats and arbitrary Erlang terms are excluded. A cross-language test vector is
included in the Python and EUnit suites.

## Validation supplied

`validation.json` records the current run. Do not treat Python/reference tests or
mocked browser transports as native Erlang/Cowboy execution. Run the included
native EUnit modules in the complete application checkout before deployment.

```sh
# From the extracted bundle:
python3 -m unittest discover -s tests -p 'test_*.py' -v
python3 tests/browser_external_services_test.py
python3 tests/browser_test.py
python3 tests/browser_traffic_test.py
python3 tests/http_preview_test.py

# From the installed complete repository, in a test node:
rebar3 compile
rebar3 eunit --module=ecai_external_services_tests
rebar3 eunit --module=ecai_external_services_http_tests
rebar3 eunit --module=ecai_flight_traffic_tests
rebar3 eunit --module=ecai_flight_tests
```

The v3 package contains a safe installer with known v1/v2 payload hashes. It
checks configuration lifecycle anchors before writing and refuses unrecognized
local edits. Existing unrelated dashboard code and provider registries are kept.

## Limits before any production aviation use

This is a demonstration and developer starting point. The optional observation
adapter does not make the router operational. There are no real weather/NOTAM
adapters, authenticated sensor provenance, ATC
separation/clearance checks, certified aircraft performance, actual reserve or
crew-duty calculations, real runway data, terrain/altitude modelling, ETOPS,
time-expanded airport slots or production dispatch approvals. Airport closure
restricts landing; corridor closure restricts passage separately. The capacity
model is one planning wave, not air-traffic separation.

A public tracking feed alone is not dispatch authority. A real integration must
use authoritative data and qualified dispatch/aviation review, isolate public
simulation from authenticated operations, bound data freshness, establish trust
in sources and require explicit human approval. Integrity/replay is useful
engineering evidence; it is not flight-safety certification.

## Files

Native: `ecai_flight_fixture`, `ecai_flight_identity`, `ecai_flight_router`,
`ecai_flight_service`, `ecai_flight_http`, `ecai_flight_origin`,
`ecai_flight_traffic`, `ecai_flight_traffic_data`.
UI: themed stylesheet, routing + traffic browser modules, template, standalone
page, sourced context JSON and local land geometry.
BDD: `steps_ecai_flight.erl` and `ecai_flight_routing.feature`.
Tests: native EUnit, Python reference, installer and Chromium component tests.
Tools: additive installer, independent receipt verifier and parity exporter.

### Reference interfaces consulted

Traffic sources, provider API terms, quota assumptions and map attribution are
recorded in `docs/ecai/FLIGHT_TRAFFIC_SOURCES.md`.

- Erlang/OTP Crypto documentation: `https://www.erlang.org/doc/apps/crypto/crypto.html`
- Cowboy request-body limits: `https://ninenines.eu/docs/en/cowboy/2.18/manual/cowboy_req.read_body/`
- FAA flight-planning context: `https://www.faa.gov/air_traffic/publications/atpubs/aip_html/part2_enr_section_1.10.html`

These references do not certify this implementation or supply the synthetic
flight/performance numbers.
