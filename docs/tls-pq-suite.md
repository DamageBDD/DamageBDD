# DamageBDD native OTP TLS and post-quantum assessment

Implementation revision: `native-otp-2` · Prepared 9 December 2026.

This replaces the Python/OpenSSL-executable collector from the supplied
`damagebdd-tls-pq-suite.zip`. Collection now uses `ssl`, `public_key`, `crypto`,
`inet` and Erlang filesystem/process APIs. There is no external collector,
subprocess fallback, new NIF, or custom TLS/cryptographic implementation.
OTP's existing cryptographic library dependency remains.

**Validation status for this correction:** this environment has no `erl` or
`erlc`; the package repository could not be resolved to install them. The Erlang code and EUnit/loopback tests have NOT been compiled or
executed here. Static checks and patch-application checks are recorded separately
in `docs/tls-pq-validation.md`. Compile and run the tests before enabling this in
a deployed runner. Do not interpret the earlier Python test log as testing this
replacement; that obsolete log is removed by the upgrade patch.

## Applying this correction

For a checkout with the previous native suite already installed:

```sh
PATCH="$HOME/Downloads/damagebdd-tls-pq-native-proplist-shutdown-fix.patch"
git apply --check "$PATCH" && git apply "$PATCH"
```

This is an incremental correction against the exact previously supplied
`damagebdd-tls-pq-native.zip` (`native-otp-1`), not a new Python-to-native
upgrade. Do not reapply the older install/upgrade patches. The updated source
ZIP contains the complete native suite, not only the changed files.

Disable assessments and finish active work before changing the collector
modules/configuration. Retain the existing origin allowlist, authorization
reference and lock directory; change the settings container to a proplist.
The cooldown format and connection budgets are unchanged.

Do not overwrite your deployment configuration with the example: migrate your
existing values. Any old map configuration now returns
`{error, tls_posture_configuration_must_be_proplist}` rather than appearing to
be disabled. This correction does not change unrelated application, wallet,
HTTP or notification settings.

## Runtime and tests

Baseline API target: OTP 27 or newer, with its normal `ssl`, `public_key` and
`crypto` applications. Native ECDHE–ML-KEM TLS groups were added in OTP 28.3;
actual availability depends on the linked libcrypto/provider configuration.
The implementation intersects `ssl:groups()` with `crypto:supports(kems)` and
still requires a successful authenticated handshake for a positive PQ finding.
Minimum API versions are not a security patch attestation. `scanner_patch_status`
remains `not_tested`.

```sh
rebar3 compile
rebar3 eunit --module=damage_tls_posture_tests,damage_tls_native_tests,damage_tls_budget_tests

# Alternatively: compile this slice with warnings-as-errors, run EUnit,
# and perform only local loopback TLS integration connections.
sh scripts/test_tls_native.sh

# On a PQ-capable CI runner: absence of PQ support becomes a failing test,
# instead of omitting the conditional hybrid interoperability test.
DAMAGE_TLS_REQUIRE_PQ=1 sh scripts/test_tls_native.sh
```

The standalone script needs OTP only; fixtures are included, and Python/OpenSSL
executables are not needed even to run its tests. Full application collection
uses DamageBDD's existing JSX dependency for report encoding. The standalone
slice tests certificate/report logic and the native probe, not the full DamageBDD
report-publication pipeline. A separate application integration run is necessary.

The test fixture CA and `server.key` are intentionally public, disposable local
test credentials. Never trust or deploy them outside the test harness.

## Configuration

Merge the entry in `config/tls_posture.config.example` into the existing `damage`
application environment. It is disabled by default. Set a real exact-origin
allowlist and a real authorization/scope reference before enabling it.

```erlang
{tls_posture, [
    {enabled, false},
    {backend, native},
    {allowed_origins, [<<"https://your-authorized-host.example">>]},
    {authorization_ref, <<"approved-scope-or-policy-reference">>},
    {lock_dir, "/var/lib/damage/tls-posture-locks"},
    {cooldown_seconds, 600},
    {handshake_timeout_seconds, 8},
    {expiry_warning_days, 14},
    {probe_hybrid, true},
    {check_legacy, false},
    {require_ocsp_staple, false}
    %% Optional operator-only CA bundle, replacing the system CA trust set:
    %% ,{ca_file, "/etc/damage/tls-assessment-ca.pem"}
]}.
```

**Project configuration rule: no maps in operator configuration.** The application
settings, sanitized collector settings, examples and positive configuration test
fixtures use proper lists of `{atom(), Value}` pairs. Nested maps, bare atoms,
non-atom keys, malformed tuples, improper lists and duplicate keys are rejected
before collection. Reports, target metadata and process state may still use maps;
they are not operator configuration. Only the named settings are forwarded into
the collector, as before.

Pre-create `lock_dir` with mode `0700`, owned by the actual DamageBDD service
account. Use a stable local filesystem, trusted operator-controlled ancestors
and a path with no symlink components. The collector refuses an unsafe/missing
directory rather than creating arbitrarily nested paths. Cooldown stamp files
are mode `0600`, checked for ownership/type/link count, bounded, checksummed,
written, synced and read back before a target socket is opened.

An optional absolute `ca_file` supplies a PEM CA bundle instead of OTP's system
CA set. This is a trust-store change from the previous OpenSSL executable: the
same host can validate differently against different CA sets. Use an explicit
bundle for controlled comparisons. No custom `ssl_opts`, feature-supplied CA,
resolver function, private-IP override, executable or feature-supplied permission
is accepted by `scan/1`.

**Proxy limitation:** any configured non-disabled `damage` proxy makes this
collector fail before DNS or target sockets. It does not silently bypass the
proxy or claim that raw `ssl` inherits `damage_gun` routing. There is no SOCKS
adapter in this revision. Conservative rejection includes hosts that might match
a Gun proxy-exclusion rule.

### Supervision

`damage_tls_sup:child_spec/0` defines the native subtree. On the first enabled
scan, `ensure_started/0` adds it as a supervised dynamic child of the existing
registered `damage_sup`. No detached worker is silently started. A normal running
DamageBDD supervisor is required; an absent/unavailable supervisor is an error.

Static registration is also supported: add `damage_tls_sup:child_spec()` to your
current `damage_sup` child list. The current supervisor source was not supplied,
so this package does not invent a context-sensitive patch for it. Existing named
subtree instances are reused. The standalone tests do not start the full app.

## Existing Gherkin/report interface

The original `steps_tls_posture.erl` is retained byte-for-byte. Its exact patterns,
`step/6`, `step_dry/6`, `tls_assessment` context entry and exclusive
`run_dir/tls-posture.json` report remain unchanged. Changing target clears old
evidence; dry runs open no sockets, resolve no names, launch no collector and
write no report. Unknown steps are not claimed by this module.

```gherkin
@security @tls @post_quantum @low_impact @concurrency_one
Feature: Certificate and hybrid transport policy

  Scenario: Assess one authorized origin once
    Given the TLS assessment target is "https://{{tls_host}}"
    When I collect the low impact TLS assessment
    Then I print the TLS assessment
    Then the TLS assessment must satisfy "web_baseline"
    Then the TLS assessment must satisfy "pq_transport"
    Then the TLS assessment must satisfy "renewal"
```

Set `tls_host` using the existing template context. Choose one of the four supplied
features per assessment, use concurrency 1 and a fresh run directory. Assertions
reuse the report and do not initiate another connection. The existing exclusive
report writer still refuses to overwrite a prior report.

Verify current-branch step discovery:

```erlang
code:ensure_loaded(steps_tls_posture).
lists:member("steps_tls_posture", damage_utils:loaded_steps()).
```

The implementation of `damage_utils:loaded_steps/0` and the complete current
application repository were not supplied. An explicit module allowlist in your
branch must include the new step module.

Local runtime diagnostics (no target connections):

```erlang
damage_tls_posture:capabilities().
```

Direct collection, under the same application policy and native supervisor:

```erlang
{ok, Report} = damage_tls_posture:scan(<<"https://your-authorized-host.example">>).
damage_tls_posture:policy_result(Report, <<"pq_transport">>).
```

The direct API returns evidence but does not write a Gherkin run directory.
Internal probe/report/budget exports are implementation/testing APIs, not a second
untrusted-user entrypoint. Only `scan/1` establishes full target authority.

## Low-impact controls

The collector makes one modern baseline TLS connection. Only after baseline
authentication succeeds may it make one hybrid-only connection and, when
explicitly enabled, two legacy-version observations. Maximum four target socket
attempts; at least one second between attempts; 1–10 seconds per handshake;
60-second guard deadline. No retries or address failover. A TLS HelloRetryRequest
can occur within an ordinary TLS connection; this is a connection budget, not a
packet budget.

One resolution is made for each DNS address family, with a combined five-second
limit. All returned addresses must pass conservative public-address checks.
Mixed answers, private/loopback/link-local addresses, common transition/translation
forms, excessive DNS results and ambiguous numeric hosts are rejected. One IP is
pinned, and the original DNS identity remains the SNI/SAN reference. Hostnames are
ASCII/A-labels; Unicode names must be converted by the operator before allowlisting.
No wildcard allowlist or implicit IDNA normalization is supplied.

There are no HTTP requests, application payloads, early data, credentials,
client certificates, malformed TLS tests, exploits, resource-exhaustion probes,
HTTP redirects or issuer/revocation fetches. Session tickets and session reuse
are disabled. TLS/certificate sizes, certificate count, callback events, SSL
process heap sizes and report size are bounded. No key logs, raw SSL state,
certificate PEM/DER, tickets or session secrets enter the public report.

These are low-impact active observations, not a promise of legality for arbitrary
third-party hosts. Apply the operator's approved scope; public reachability does
not itself constitute authorization. No public host was assessed while preparing
this replacement.

## Persistence, cancellation and recovery

A supervised `damage_tls_guard` serializes local assessments. Atomic creation of
`native-active.lock` additionally excludes cooperating native BEAM instances
sharing the same local lock directory. Both origin and IP cooldowns are consumed
before target I/O, including failed observations. Old Python decimal timestamps
are accepted and rounded conservatively on migration. Native checksummed stamps
reject corruption, empty content, oversized files and future timestamps.

Normal caller termination, deadline or supervisor shutdown cancels the linked
worker. Admission is released only after worker termination is observed. The
resolver is linked to that worker; SSL sockets belong to the worker and are
closed in normal cleanup or on owner termination. Native lifecycle behavior
still needs verification by the provided tests in the target OTP runtime.

An uncatchable guard/VM crash may leave `native-active.lock`. It is deliberately
not reclaimed by PID age, clock time or a TTL. A later runner fails closed rather
than assuming a remote/local worker has stopped. Confirm that all old worker/VM
instances using this directory have stopped, inspect the directory, then remove
only the stale mutex directory. Preserve every `.stamp` file. Do not automate
stale-lock deletion. Normal release removes the token and mutex; checksummed
cooldowns survive process and ordinary node restarts.

File sync is used, but this is not a distributed transactional store or a formal
power-loss durability guarantee for every filesystem/mount. Keep a reliable UTC
clock; an operator-controlled forward clock jump across a reboot cannot be
resolved by a local timestamp alone. Multiple machines or isolated container
filesystems need centralized admission. Do not scale this feature as a load test.

## Evidence differences from the subprocess collector

### PQ transport

The three approved OTP group atoms are `x25519mlkem768`, `secp256r1mlkem768` and
`secp384r1mlkem1024`. They are selected from runtime-supported groups/KEMs, never
from a server banner or arbitrary text containing “quantum”.

The public connection metadata used here does not expose a TLS 1.3 negotiated
group. A successful fresh, authenticated TLS 1.3 handshake with ONLY approved
hybrid groups allowed is the positive evidence. The report records
`restricted_offer_full_authenticated_handshake`. With exactly one group offered,
that group can be identified by the restriction; with several groups,
`selected_group` remains null. The baseline mixed-group handshake cannot claim
hybrid negotiation merely because a hybrid was offered, and normally has an
unknown `baseline_hndl_resistance`. Every positive hybrid observation rechecks
its own leaf and visited certificate algorithm policy, because two handshakes
can receive different certificates.

Lack of local KEM support, a rejected offer or a timeout is not a proof of target
non-support. These remain `unknown`. A hybrid transport pass is not a PQ signature,
CertificateVerify, PKI-path or complete end-to-end “quantum safe” finding.

### Certificates and chain

`ssl:peercert/1` supplies the leaf on success. The verification callback collects
bounded certificates encountered during path validation and never overrides a
`bad_cert`. SAN identity is explicitly checked for both DNS and IP targets; IP
SNI disablement therefore does not disable identity policy.

Callback certificates are not the exact server-sent chain. Consequently,
`inventory.presented_chain` is empty, `presented_chain_complete` is false, and
`validation_path_certificates` carries accurately scoped callback observations.
Their fingerprints are of re-encoded DER, while the successful leaf fingerprint
uses the actual DER returned by OTP. On early validation failure, a rejected
certificate can be recorded without inventing that it is the server leaf.

The baseline policy additionally requires algorithm-strength checks on visited
certificates. Leaf keys support RSA >=2048, mapped named curves >=256, EdDSA and
recognized standardized PQ signature OIDs. Unmapped curves/algorithms are
unknown. Signature policy is deliberately conservative: known SHA-256-or-stronger
signatures, EdDSA or recognized PQ signature OIDs. RSA-PSS parameters are checked;
unrecognized combinations do not silently pass. This is not byte-for-byte parity
with the old OpenSSL authentication-level policy.

### Compression limitation

TLS 1.3 null compression follows from the protocol and is labelled as such.
The public OTP metadata used here does not expose TLS 1.2 compression, so that
check remains `unknown` on TLS 1.2. **The unchanged fail-closed `web_baseline`
and `pq_transport` gates therefore do not pass a TLS-1.2-only baseline in this
revision.** Inventory and renewal checks still work. Do not remove this check or
reinterpret unknown as pass just to obtain a green result. TLS compression is
not HTTP compression.

### OCSP and CT

Default: `require_ocsp_staple => false`. Revocation is `not_tested`, not “good”.
Set the switch to true to request strict OTP stapling validation; missing or bad
staples abort validation rather than being accepted by a permissive callback.
A successful strict handshake reports leaf-staple validation only, not complete
chain-wide revocation assurance. No direct OCSP/CRL/AIA fallback is made.
Must-Staple never passes without a validated staple. A disabled observation does
not establish that the server omitted a staple; its result is unknown.
Embedded SCT counting is metadata only, not CT-policy/log-signature validation.

### Report compatibility

`schema_version` stays 1 and the existing check/policy names and status vocabulary
remain. Native fields are additive; `tools.collector` identifies the backend.
OpenSSL process-exit fields no longer exist, selected cipher evidence is a
structured map, and evidence-unavailable fields remain null rather than fabricated
strings. Consumers relying on old OpenSSL-specific subfields must be updated.
The old date-sensitive advisory claims are not carried forward as verified facts;
`catalogue_reviewed_on` is null. This revision is an implementation migration,
not a claim to have re-audited every current vulnerability advisory.

## OTP references

These primary sources were consulted for API behavior; they are not substitutes
for compiling and testing this implementation in your deployment:

- SSL API, verification callbacks, bounded handshakes, stapling, public connection
  information and supported groups: https://www.erlang.org/doc/apps/ssl/ssl.html
- Public-key records/certificate APIs: https://www.erlang.org/doc/apps/public_key/public_key.html
- KEM capability inspection and linked library information: https://www.erlang.org/doc/apps/crypto/crypto.html
- OTP 28.3 release notes (hybrid groups): https://www.erlang.org/patches/OTP-28.3
