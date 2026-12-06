# Validation report

## Executed in this environment

| Check | Result | Evidence |
|---|---|---|
| Node API/client unit tests | 14 passed, 0 failed | node-tests.txt |
| Python installer tests | 14 passed, 0 failed | installer-tests.txt |
| Chromium browser checks, mocked HTTP/XMPP | 9 passed | browser-tests.txt, browser-results.json |
| JavaScript syntax | All five JS modules passed `node --check` | Reproducible from overlay |
| Runtime OpenAPI/handler route parity | 14 operations match | openapi-runtime.yaml and damage_jabber_http.erl |
| Full overlay install on supplied damage_http source | Applied, exact generated patch accepted by `git apply --check`, second install no-op | overlay-integration.txt |
| Erlang delimiter balance scan | Passed | Static scan only; NOT parsing, compilation or type checking |

The installer fixture used the real supplied `damage_http.erl` and an explicitly
synthetic supervisor. The actual supervisor was not supplied; this is not proof
that the complete user repository builds or starts. The installer generates a
fresh patch from the user's real supervisor rather than distributing that fixture.
Input source digests and missing integration points are recorded in source-bases.json.

The browser environment blocks URL navigation. The test executes the actual JS
module logic in Chromium using Blob modules, with imports and the stylesheet URL
rewritten by the harness, and mocked fetch/WebSocket transports. It exercises DOM
rendering, markup escaping, account switching, wallet callbacks, idempotent result
presentation and the XMPP client state machine. It does not exercise Cowboy,
Trails dispatch, ejabberd, browser network policy, TLS or a real model/wallet.

## Included, not executed

- `damage_jabber_tests.erl`: EUnit tests for name rules, role/policy denial, CSRF,
  complete-snapshot reconciliation, quarantine, strict upstream normalisation,
  corpus boundaries, encrypted envelope binding, signature verification, store
  restart, owner-bound idempotency and conversation isolation.
- Four runtime HTTP Gherkin scenarios with disposable fixtures.
- Eight original proposal scenarios preserved under design/features.

## Not verified

Erlang/rebar3 compilation and EUnit execution, Sophia compilation and contract
security review, actual AE node dry-run/confirmation/reorganisation behaviour,
installed ejabberd API responses, real OAuth/SASL/WSS login and active-session
revocation, ECAI adapter ACLs/inference, dashboard auth and wallet integration,
full-project regression suite, load testing and any distributed/HA behaviour.
No production deployment or remote repository change was performed.

Erlang and rebar3 are absent from this environment. A delimiter scan is not a
substitute for compilation. Keep enabled=false until the real checkout passes
compilation, unit tests and the testnet integration gates in OPERATIONS.md.
