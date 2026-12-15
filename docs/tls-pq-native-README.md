# DamageBDD native OTP TLS/PQ collector

Revision `native-otp-2`: proplist-only configuration and corrected worker-death
socket-closure regression. See [installation and design notes](tls-pq-suite.md).

Apply `damagebdd-tls-pq-native-proplist-shutdown-fix.patch` to the previously
installed native suite. Do not apply an earlier install/upgrade patch again.
The source ZIP is the complete updated overlay; it is not the incremental patch.

Configuration is always a proplist, including sanitized settings. Maps and
ambiguous duplicate keys are rejected. Report/evidence and runtime state remain
maps. The requirement is enforced by regression tests, not just an example.

The cancellation test allows bounded warning `user_canceled`/`close_notify`
records (and a queued TLS 1.3 compatibility CCS), but still requires actual socket
EOF. Alert-only-without-EOF, application data, malformed records, excessive data
and timeout are failures. Collector TLS verification is not relaxed.

**Not compiled or executed here:** `erl`/`erlc` are unavailable. The user-provided
run is evidence about the earlier revision, not a passing run of this correction.
See [the validation record](tls-pq-validation.md).

No Python, OpenSSL executable, or new custom NIF is required by the collector or
its test runner. Run `sh scripts/test_tls_native.sh` from this tree or a checkout.
