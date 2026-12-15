# Native collector validation record

Prepared 9 December 2026. This record concerns correction `native-otp-2`.

## Source and user-reported result

The patch baseline is the exact previously supplied `damagebdd-tls-pq-native.zip`.
The user reported 166 EUnit tests with one failure: the worker-death test read
`<<21,3,3,0,2,1,90>>` instead of immediate EOF. That is not proof of a leaking
socket: it is a cancellation alert, and the old test stopped before reading
closure. Conversely, the alert alone does not prove the socket subsequently
closed. The corrected test requires that closure explicitly.

The user's clipped compiler warning cannot establish the location of every
warning. A constant-false assertion in the PQ-required branch was found in the
baseline and replaced by a deferred explicit test failure.

## Checks performed for this correction

See `test-results/native-proplist-fix-static.log` and
`test-results/native-proplist-fix-patch.log` for exact executed checks.
Source token/delimiter checks, source invariants, shell syntax, whitespace and
patch-application checks are not substitutes for Erlang compilation or EUnit.
The unchanged step module, existing step/assertion tests, certificate fixtures
and Gherkin features were checked against the baseline archive.
No public hosts were assessed.

## Not executed here

The container has no `erl`, `erlc` or `rebar3`. Package repository DNS could not
be resolved, so provisioning failed. The updated standalone test attempt exits
at the missing-toolchain check. None of the following is claimed as passing:

- Erlang compilation, warnings-as-errors compilation or Dialyzer;
- EUnit, native TLS/PQ loopback interoperability or socket cancellation tests;
- Full DamageBDD supervision, step discovery, report publication or deployment.

Older logs named `native-static-checks.log`, `native-erlang-attempt.log` and
`native-patch-application.log` are historical records for `native-otp-1`, not
successful runtime validation of this correction.

## Regression coverage added/updated

- Proplist-only input and sanitized output, defaults and the example config.
- Map/nested-map, duplicate-key and malformed-entry rejection before collection.
- Proplist CA bundle loading without fallback on an invalid configured bundle.
- Complete ClientHello consumption before cancellation.
- Bounded alert draining that still requires EOF under one monotonic deadline.
- Immediate EOF, cancellation alert plus EOF, and alert-without-EOF timeout.
- Rejection of truncated/unexpected TLS records, application data and byte-limit
  overflow while waiting for closure.
- Required-but-unavailable PQ support still fails its test, without a
  compile-time constant-false comparison.

Run in the repository:

```sh
rebar3 compile
rebar3 eunit --module=damage_tls_posture_tests,damage_tls_native_tests,damage_tls_budget_tests
sh scripts/test_tls_native.sh
DAMAGE_TLS_REQUIRE_PQ=1 sh scripts/test_tls_native.sh  # PQ-capable CI only
```

Keep collection disabled until native tests and application integration checks
pass on the deployed OTP/runtime.
