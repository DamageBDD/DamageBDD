# ECAI Flow v0.1: implementation and operating notes

## Product boundary

This release implements the first sandbox contribution loop: discover a bounded
claim, inspect evidence and an illustrative patch, replay fixed checks, record a
scenario draft/challenge/practice review, inspect a receipt, and stop after a
chosen contribution budget. It intentionally has four finite missions rather
than a manufactured infinite supply of work.

It is an additive ECAI application surface, not an alternative authorization
layer for existing Damage or ECAI administrative endpoints. It does not import
live review queue entries, consult private knowledge indexes, perform elliptic
curve mappings, grant reputation, or turn hashes into proofs of truth. Retrieval
in this version is direct lookup of packaged versioned fixture bundles. The
interface preserves a place for richer ECAI retrieval later without claiming
that such retrieval is already wired.

## Files and integration

`apps/ecai/src/ecai_flow_fixture.erl` reads and verifies the packaged catalog and
bundle byte hashes, then evaluates an allowlisted fixture kind. The only evaluator
branches are payment, food, energy and logistics. No submitted code is executed.

`apps/ecai/src/ecai_flow_srv.erl` serializes practice sessions, replays,
contributions and idempotent retries. Session tokens are 32 cryptographically
random bytes encoded as lowercase hex, held server-side only by SHA-256 lookup.
Each session owns its runs and receipts. Everything is volatile and bounded.

`apps/ecai/src/ecai_flow_http.erl` exposes the public sandbox and same-origin web
entry. It has strict JSON body size/type handling, origin checks, method checks,
no cookie authentication, no CORS wildcard, and no live authorization routes.
The implementation uses the existing project's OTP JSON API; OTP 27+ is required.

`apps/damage/src/steps_ecai_flow.erl` implements four exact Damage step patterns.
The inspected Damage version discovers compiled `steps_*.beam` modules on the
code path. Documentation calls return descriptions rather than executing steps.
The feature is `apps/ecai/priv/features/ecai_flow_demo.feature`. Run it using your
normal Damage feature execution configuration with ECAI on the code path. It
asserts a baseline failure and bounded candidate success; it does not mint a
Flow receipt or assert a real-world outcome.

The installer adds the handler beside `ecai_dashboard`, the server to `ecai_sup`,
and a guest-accessible link to `/flow`. On newer markup it prefers an existing
`navApplicationsLabel` group; otherwise it places the link before More tools.
It does not modify console authentication logic or other application permissions.

`clients/ecai_flow` is the native Flutter client. It uses native HTTP through
`dart:io`, so it intentionally is not the web client. The browser companion lives
under `apps/ecai/priv/static/flow`. Both speak the same protocol.

`tools/ecai-flow/core.mjs` and `serve.mjs` provide a dependency-free Node reference
implementation for local development. This is not the Erlang service. It runs
its own mirror of the four evaluator functions over the same fixture files.
Run IDs, timestamps, JSON serialization order and engine labels differ between
implementations. Compare parsed behavior, not receipt bytes across engines.

## API

Prefix: `/ecai/flow/v1`. JSON envelope on success: `{"ok":true,"data":{...}}`.
On failure: `{"ok":false,"error":"machine_readable_code"}`.

| Method | Path | Access and behavior |
| --- | --- | --- |
| GET | `/catalog` | Public, four mission descriptors with bundle hashes |
| GET | `/missions/:id` | Public, fixed bundle and its byte identity |
| POST | `/sessions` | Public, body `{"budget":1}`, `3`, or `5`; returns a demo token |
| GET | `/session` | Demo bearer; own progress and receipts |
| POST | `/missions/:id/run` | Demo bearer and idempotency key; body `bundle_sha256` |
| POST | `/missions/:id/contributions` | Demo bearer and idempotency key; bounded contribution |
| GET | `/receipts/:id` | Demo bearer; only this session's receipt |

A demo bearer is `Authorization: Bearer <64-lowercase-hex-token>`. It is not an
ECAI account credential and is never sent to existing account, wallet, admin,
indexing, payment or merge endpoints. Idempotency keys are 16–128 ASCII letters,
digits, underscores or hyphens. Never put tokens in URLs or analytics logs.

### Contributions

Common required fields: `kind`, `bundle_sha256`, and `note` (8–2000 characters).
Unknown top-level fields, including client-supplied actor/role, are rejected.

`challenge` records an observation and requires no passing run. The note is
stored as text and escaped by the clients; it is not executed.

`propose_scenario` additionally requires a `scenario` object containing only
`given`, `when`, and `then`, each 3–500 characters. This remains a draft; it is
not executed and does not alter the accepted bundle or expected results.

`practice_approve` additionally requires the exact current session-owned
`run_id`, `run_sha256`, and `acknowledge_scope:true`. All packaged candidate checks
must have passed. A fresh replay supersedes the prior run; old run references
are rejected even when the bundle itself has not changed. A changed bundle
hash is rejected before action admission.

One contribution of each kind per mission per session is allowed. Every accepted
contribution consumes one session budget unit. There is no quality ranking,
maintainer acceptance, payout, production approval, or public score.

A previously successful operation retried with the same key and body returns its
original response. Reusing a key for another operation/body fails with 409.
Clients preserve the key through transport failures, including a repeated manual
retry of the same form. After a session expires, old keys cannot restore it.

### Receipts and evidence

`payload_json` is the exact UTF-8 JSON string whose bytes are hashed. It is not
RFC 8785 canonical JSON and no cross-runtime byte identity is claimed. To check:

1. Hash UTF-8 bytes of `payload_json` using SHA-256.
2. Compare the result with `receipt_sha256` (or `run_sha256` for a replay).
3. Parse `payload_json` and confirm that every displayed payload field matches
   the corresponding envelope field.

Both clients do these checks. **There is no digital signature.** An attacker
could replace an entire unsigned envelope and recompute its hash. TLS authenticates
the connected service; the receipt does not independently authenticate an issuer.
A matching hash proves neither correctness nor maintainer acceptance.

Every contribution receipt says `recorded_for_practice`, `mode:sandbox`,
`authority:none`, `signature:none`, and `real_world_outcome:not_measured`.
Run evidence says `damage_bdd_executed:false` because the UI calls the fixed
fixture evaluator, not the Gherkin feature runner. Do not relabel it as a Damage
execution attestation.

The bundle digest covers the exact packaged JSON bytes, including fixtures,
illustrative patch, descriptions and named runner/policy versions. It is not a
complete binary/build attestation for the running service. Bump runner version
and fixture hashes whenever evaluator semantics change.

## Bounds and state

| Control | v0.1 value |
| --- | --- |
| Session lifetime | 2 hours, not sliding |
| Global live session cap | 256 |
| Session creation | 10 per peer per minute |
| Admission-map peer cap | 1024 active peers |
| Request body | 16 KiB |
| Request body read deadline, Erlang | 5 seconds |
| Fixed replay limit | 24 per session |
| Idempotency record cap | 80 per session |
| Contribution budget | 1, 3 or 5 |
| User scenario/code execution | Disabled; no path exists |
| Merge/deploy/spend authority | None; no path exists |

These are bounded fixture operations, not general-purpose resource sandboxing.
Anonymous internet exposure still needs TLS, upstream request/connection limits,
monitoring and abuse controls. The Node reference server is deliberately loopback
only. The Erlang handler uses the direct socket peer for admission; behind a
reverse proxy, users share that peer's creation quota. Do not blindly trust
client-supplied X-Forwarded-For. Configure per-client limits at the trusted edge.

The web client keeps its bearer in tab sessionStorage when available; the native
client keeps it in memory. No account sync or offline mutation queue exists.
Closing the native app, losing tab storage, expiration or a server restart can
remove access to receipts. Export/copy receipts before that happens. Do not enter
private data into the public practice forms.

## Configuration and operations

Public practice is enabled by default after installing the integration:

```erlang
{ecai, [
    {flow_demo_enabled, true},
    %% Set the exact externally visible origin when TLS terminates at a proxy.
    %% No trailing slash. Optional for direct, same-origin access.
    {flow_public_origin, <<"https://YOUR_HOST">>}
]}.
```

Merge these keys into the existing `ecai` application tuple; do not add a duplicate
tuple or replace the rest of `sys.config`. Set `flow_demo_enabled` to `false` to
return 503 from Flow routes and omit its supervised server at the next start.
Changing the flag at runtime does not dynamically create a missing child; restart
through the normal release process. The static assets can remain publicly readable.

There is no automatic connection to `ecai_code_review_queue`. Keep
`code_admin_enabled`, review/push roles, payment keys, production runners and
existing authorization rules unchanged. Do not grant them to demo sessions.

Before internet deployment, compile and run the Erlang tests; exercise this UI
against the actual Cowboy endpoint and its proxy/TLS arrangement; verify origin
and size-limit handling; inspect logging redaction and run dependency/security
review. Those deployment checks were not performed in the build environment.

## Native development

The Dart application uses Flutter Material components, adaptive navigation and
scrollable inspection/review dialogs. It includes Flow, Missions, Inbox, Impact,
explicit practice-review acknowledgement, receipt inspection and clipboard export.
No haptic, push, background, microphone, wallet or payment permissions are requested.

Run `python3 tool/bootstrap.py` to generate host projects using your installed SDK.
The script preserves existing host projects, adds Android internet permission,
allows cleartext only in the Android debug manifest, and adds outbound networking
to macOS sandbox entitlements. Generated host projects are initially ignored by
Git so they can be reviewed before explicitly committing release configurations.
Release-mode Dart rejects HTTP endpoints. No TLS certificate bypass is implemented.

Run `flutter pub get`, commit the resolved application lockfile after review, then
`flutter analyze` and `flutter test`. The bundle does not claim a tested Flutter
SDK/engine version or contain signed native binaries. Platform-specific builds
and app-store policies require their own verification.

## Tests

```sh
node --test tools/ecai-flow/core.test.mjs
python3 tools/ecai-flow/test_browser.py
python3 tools/ecai-flow/test_install.py
rebar3 eunit --module=ecai_flow_tests
cd clients/ecai_flow && flutter analyze && flutter test
```

Browser tests need Playwright and Chromium. The default browser mode navigates
to a real local HTTP server. Set `CHROMIUM_PATH` if needed. Restricted render-only
environments can use `FLOW_LOCAL_DOM=1`: this uses actual UI source loaded into
an about:blank DOM plus explicit test bridges for HTTP, SHA-256 and sessionStorage.
It never changes managed browser policies. That mode is not a substitute for
checking browser network security, CSP, TLS, storage or device behavior.

The supplied Erlang tests cover fixed checks, origin construction, stale bundles,
stale evidence, explicit acknowledgement, owner isolation, replay bounds,
idempotency, draft-only scenarios, expiration and rejection of production actions.
The supplied Flutter tests cover receipt integrity, endpoint constraints, mobile
layout and replay-before-review gating. They were not executed in this environment.

## Deliberate next boundaries

Before enabling real work: add authenticated account ownership and durable
storage; read-only adapters for explicitly approved live review sources; authoritative
role and policy evaluation; separately isolated Damage jobs; evidence/build
attestations with issuer signatures; and audited human authorization tied to exact
repository state. Add independent review and measured impact before displaying
acceptance, savings or real-world outcome claims. Neither popularity nor a
practice contribution history should ever grant production authority by itself.
