# Flight Traffic v3 — operator setup and boundaries

## Permission before enabling

Live observations are **disabled by default**. OpenSky's published terms require
written permission for commercial/for-profit use and operational API integration.
The default terms also restrict redistribution and publication of identifying
fields. This public dashboard exposes callsigns/ICAO24 and positions: obtain an
agreement explicitly permitting your intended **public display/redistribution**,
not just a private research account or a working API credential. A configuration
flag does not grant any rights or represent a legal determination.

Terms checked 14 November 2026:
https://opensky-network.org/about/terms-of-use

The dated Airportia context and local Natural Earth basemap do not need an OpenSky
connection. The routing lab works independently of all live traffic feeds.

## Configuration

Configure the production connection at **Settings → External services**
(`/dashboard#external-services`), not through operating-system environment
variables. The page is restricted to managed node administrators. It provides
OpenSky enablement, permission confirmation, explicit authentication mode, client
ID, write-only secret replacement/unlink, polling interval and public origin.

The existing DamageBDD vault encrypts client secrets. The native ECAI registry
persists only non-secret settings and scoped vault references. Dashboard changes
are revisioned, survive restart and reconfigure the shared traffic adapter. A save
invalidates old tokens, workers and observations without bypassing the current
request cooldown. Missing/locked credentials cannot silently select anonymous
access. The API and adapter are disabled from external use until deliberately
configured; the local Python visual preview never reads service environment
variables and stays disconnected by default.

See [EXTERNAL_SERVICES.md](EXTERNAL_SERVICES.md) for the complete schema, startup
configuration, precedence, migration table, security boundaries and tests. The
baseline example is `apps/ecai/priv/config/external_services.example.config`.
Existing v2 traffic environment variables and old standalone application keys
are no longer read. Populate the new settings before expecting observations.

## Shared cache and quotas

`ecai_flight_traffic` is a supervised gen_server with one monitored fetch worker
per node. Requests for `/ecai/flights/traffic` only read the node's cache; browser
refreshes do not trigger provider calls. The browser reads at 30-second intervals
while visible; startup polling is temporarily faster, also cache-only.

The minimum upstream cadence is 900 seconds in explicitly selected anonymous
mode or 120 seconds in OAuth2 mode. Missing OAuth2 credentials disable requests;
they do not select anonymous mode. The operator may increase the interval to
86,400 seconds. These are this adapter's conservative limits, not provider
entitlements. Check the current allowance for the configured account and other
consumers; quota responses still control backoff. Multiple application nodes
have separate caches: elect one ingestion node or budget all nodes together.

A 429 honours integer Retry-After and X-Rate-Limit-Retry-After-Seconds, with a
minimum one-hour quota delay and a maximum two-day delay. HTTP-date Retry-After
is not parsed; the conservative fallback remains. Other errors retry on the
configured cadence. OAuth tokens are reused until their expiry margin; 401
invalidates the token for the next scheduled attempt, without a retry storm.

Native worker watchdog: 35 seconds. HTTP read budget: 14 seconds for observations
and 10 for a token. Successful response bodies are streamed with a 12 MiB cap;
tokens have a 64 KiB cap. HTTP error responses are size-checked on receipt, so
inets may buffer them before rejection; do not describe this as an upstream
hard memory sandbox. TLS certificates and hostnames are checked, redirects are
disabled, and hosts/URLs are fixed in code. Proxy-level limits remain important.

## Measurement and display rules

Input is capped at 60,000 state rows. Malformed states are excluded; aircraft are
deduplicated by ICAO24 with newest last_contact retained. The observation count
requires a last_contact no more than 120 seconds before the provider snapshot.
Airborne requires on_ground=false. A plotted marker additionally requires valid
coordinates and a position no older than 120 seconds relative to that snapshot.
Null or invalid coordinates are never plotted at (0, 0).

At most 12,000 positioned observations are retained for display, sorted by newest
position then ICAO24. The metric is counted BEFORE that display cap, and the UI
shows both numbers. Search covers the retained observations; the accessible,
scrollable table shows its first 25 matches. This is a display subset, not an
estimator or statistical sample of aircraft outside provider coverage.

Freshness uses the server's time, advanced by a monotonic browser timer:

| State | Meaning |
|---|---|
| Not connected | Disabled; no real observed count or positions |
| Permission required | Operator has not confirmed appropriate permission |
| Connecting | Enabled, no completed snapshot yet |
| Live snapshot | Snapshot age at most 120 seconds, no current fetch error |
| Cached snapshot | Age over 120 and at most 1,800 seconds |
| Stale snapshot | Age over 1,800 seconds |
| Feed degraded | An error occurred; a previous snapshot is retained and labelled |
| Unavailable | No valid snapshot and provider request failed |

The 15-minute anonymous cadence means most displayed data will correctly be
labelled cached, not continuously live. Ages appear independently of the badge.
The generated test harness uses a separate TEST FIXTURE badge and on-map warning;
normal preview/deployment code never generates simulated live observations.

Position, barometric altitude, speed, heading and callsign are observations, not
authenticated truth. Departure/destination, passengers, fuel, operational status,
weather and airworthiness are not inferred. The observation layer never calls the
route planner for a real aircraft. No claims of global fleet optimisation follow
from the 13,000-row UI load test.

## Reverse-proxy configuration

The public demo retains its same-origin Fetch Metadata handling for HTTPS
termination before Cowboy, without blindly trusting forwarded headers. Configure
an optional exact public origin through Settings → External services or the
`external_services.flight_demo.public_origin` deployment baseline. Use an HTTP(S)
origin with no trailing slash/path. The admin settings handler additionally
requires an authorized managed node administrator and an exact bearer token for
writes; public-demo access never grants settings authority.

## Deployment checks

```sh
rebar3 compile
rebar3 eunit --module=ecai_flight_tests
rebar3 eunit --module=ecai_flight_traffic_tests
rebar3 eunit --module=ecai_external_services_tests
rebar3 eunit --module=ecai_external_services_http_tests
curl -sS https://your-dashboard.example/ecai/flights/traffic
```

The native implementation and EUnit tests are supplied but were NOT compiled/run
in the build environment. Actual OAuth/API exchange was NOT verified there.
Before enabling public display, verify your licence, successful ingestion, source
age, denial/rate-limit behaviour, TLS/proxy headers and intended cache topology.
Browser appearance was tested with component fixtures, not your latest complete
production dashboard. `validation.json` identifies each executed/not-executed step.

The bundled Python preview uses a separate standard-library reference adapter,
which stays disconnected by default and ignores the old service environment
variables. Production configuration and credentials belong to the native ECAI
registry. The preview binds to localhost and is not a public server. Tests inject
explicit fixtures without creating a public administration endpoint. Neither
adapter writes provider snapshots or persistent traffic history. The native
registry separately persists settings references and stores client secrets in
the existing encrypted DamageBDD vault.
