# Proplist configuration and TLS cancellation regression correction

Prepared 9 December 2026; revision `native-otp-2`.

## Basis

The exact source is the previously supplied `damagebdd-tls-pq-native.zip`.
The user reported 166 EUnit tests with one failure in
`socket_owner_death_closes_stalled_handshake_test_`:

```text
expected: closed
     got: {ok,<<21,3,3,0,2,1,90>>}
```

These bytes are a TLS alert record carrying warning-level `user_canceled`.
The preceding truncated `guard evaluates to 'false'` message does not identify a
source location. The source does contain a constant-false conditional EUnit
assertion for missing required PQ capability, which this correction replaces
with an explicit deferred test error; it remains a failure when PQ is required.

## Correction

The server-side test consumes the complete initial ClientHello record before
notifying the test driver to kill the worker. It then drains at most 1,024 bytes
under one monotonic deadline. Only complete warning `user_canceled` and
`close_notify` alert records, plus a queued compatibility CCS, are allowed.
A pass requires actual `{error,closed}` from TCP; receiving an alert is not
sufficient. Production handshake or verification behavior is not changed by
this test correction. All helper traffic is confined to loopback.

All operator settings and their internal sanitized form use proplists. Map
configuration is rejected with a specific error. Duplicate keys, malformed
entries and nested maps are rejected, and positive fixture configuration plus
CA bundle loading exercise proplist input. Report/evidence maps are unchanged.

## Apply

```sh
PATCH="$HOME/Downloads/damagebdd-tls-pq-native-proplist-shutdown-fix.patch"
git apply --check "$PATCH" && git apply "$PATCH"
rebar3 compile
rebar3 eunit --module=damage_tls_posture_tests,damage_tls_native_tests,damage_tls_budget_tests
sh scripts/test_tls_native.sh
```

Preserve the settings values and existing lock directory while changing the
configuration syntax. The patch edits the example, not your actual `sys.config`.
Disable collection and finish active assessments before a module/config upgrade.

The standalone script uses `erlc -Werror`. On PQ-capable CI also run:

```sh
DAMAGE_TLS_REQUIRE_PQ=1 sh scripts/test_tls_native.sh
```

## Protocol references

- RFC 8446, sections 5 and 6: TLS records and alerts,
  https://www.rfc-editor.org/rfc/rfc8446.html
- OTP `gen_tcp:recv/3`: a TCP receive is not a TLS record boundary,
  https://www.erlang.org/doc/apps/kernel/gen_tcp.html

## Validation boundary

This correction has not been compiled or run in Erlang here. The container has
no `erl`, `erlc` or `rebar3`, and package-source DNS was unavailable. Static and
patch-application checks are recorded separately. The 166-test output belongs
to the user's earlier run; it must not be represented as a successful run of the
new code. No public target was assessed.
