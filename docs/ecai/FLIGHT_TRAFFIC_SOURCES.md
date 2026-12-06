# Traffic sources, attribution and provenance

Sources checked 14 November 2026. Public URLs are recorded for reproducibility;
no upstream credentials or private observations are bundled.

## Dated daily context — Airportia

Source: Airportia, “Airportia Flights Monitor: daily flights worldwide
(7-day average of flights tracked)”.
https://www.airportia.com/flights-monitor/

Window: seven days ending 12 November 2026. Retrieved 14 November 2026.
Total 100,381/day, international 35,144/day, domestic 65,237/day.
Dataset scope: tracked scheduled commercial flights with a recorded actual
departure or arrival, including tracked cargo; cancellations excluded and
codeshares deduplicated. It is not every flight in the air; private/military
activity is outside this dataset's stated scope.

Licence: CC BY 4.0, as stated by the publisher. The bundle selects three figures,
stores them in `ecai-flight-traffic-context.json`, and adds descriptive labels.
No figures are represented as simultaneous live airborne observations.
Attribution, original source link, licence link and retrieval date remain visible.
https://creativecommons.org/licenses/by/4.0/

This JSON is deliberately a dated snapshot, not an undocumented scraping service.
Refresh the figures and period/retrieval dates together from a permitted source;
never just change the label to “today”. The browser reads the JSON, not a remote
statistics website.

## Annual-average forecast — IATA

IATA Sustainability and Economics, Global Outlook for Air Transport,
“Energy in Crisis”, June 2026, page 38, Table 12, Flights (million), 2026F: 38.7.
https://www.iata.org/en/iata-repository/publications/economic-reports/global-outlook-for-air-transport-june-2026/

Derived daily mean = 38,700,000 / 365 = about 106,027; the UI rounds to about
106,000/day. This is an annual forecast benchmark, not current traffic, and not a
substitute for Airportia's different coverage/window. No report PDF or graphics
are redistributed. Only this attributed figure and derived calculation are used.

## Optional observations — OpenSky Network

Official REST API and schema:
https://openskynetwork.github.io/opensky-api/rest.html
State vectors: https://opensky-network.org/api/states/all
Terms: https://opensky-network.org/about/terms-of-use

No live snapshot is bundled. The provider adapter is disabled until explicit
permission and setup. An account/API credential is not a public-redistribution
licence. Read FLIGHT_TRAFFIC.md and obtain written permission covering the
public identifier/position display and intended use.

Provider-required citation:
Matthias Schäfer, Martin Strohmeier, Vincent Lenders, Ivan Martinovic and
Matthias Wilhelm, “Bringing Up OpenSky: A Large-scale ADS-B Sensor Network for
Research”, Proceedings of IPSN, 2014, pp. 83–94.

The position API does not supply routes or fuel. Coverage may be incomplete or
delayed; this UI never calls a provider-observed count a complete global total.

## Basemap — Natural Earth

Made with Natural Earth. https://www.naturalearthdata.com/
Terms: https://www.naturalearthdata.com/about/terms-of-use/

Natural Earth data is public domain. `ecai-flight-land.json` was generated from
a locally installed Natural Earth low-resolution world shapefile. Polygons were
dissolved into land geometry, simplified by 0.35 degrees, rounded to two decimal
places and stripped of country attributes and internal boundaries. The result is
83 polygon rings. This is a decorative geographic overview, not aeronautical
charting or certified navigation data. It requires no remote tiles or CDN.

## Test observations

`tests/browser_traffic_test.py` generates seeded, artificial position clusters
solely to test rendering and response validation. They are NOT empirical density,
observed flights, measured live counts, or a representation of provider coverage.
Screenshots with these records prominently say TEST FIXTURE and GENERATED TEST
DATA — NOT LIVE. No generated test dataset is installed as a live fallback.
