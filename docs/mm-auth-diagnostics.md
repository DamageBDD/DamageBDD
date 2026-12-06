# Coinstore 1401 / authentication diagnostics hotfix

Applies to the `damagebdd-mm-fix.zip` supplied in this conversation. This changes
only the live-MM adapter and its error-redaction boundary; it does not enable
trading, widen budgets, clear the order journal, or change credentials.

## What is known

The supplied preview returned `{error,{exchange_rejected,<<"1401">>}}`.
Coinstore documents 1401 for multiple causes (including IP allowlist rejection
and signature failure). The prior adapter omitted the exchange message and
endpoint, and also translated every HTTP 403 into application code 1401. The
reported tuple therefore does not prove either an invalid key or a signer bug.

The HMAC algorithm is unchanged. It matches the documented two-stage HMAC-SHA256
scheme: lowercase hex of the first HMAC is the second HMAC's key; the exact query
and JSON bytes sent are signed. The first call in preview is accountList, followed
by active orders and market metadata/depth. The original error has no endpoint,
so a later call cannot be ruled out from it alone.

Reference: https://coinstore-openapi.github.io/en/ (Signature Authentication,
Create APIkey, Error Code). Consulted 2026-11-15.

## Apply from the repository root

```sh
git apply --check ~/Downloads/damagebdd-mm-auth-diagnostics.patch
git apply ~/Downloads/damagebdd-mm-auth-diagnostics.patch
rebar3 compile
rebar3 eunit --module=damage_mm_auth_tests
rebar3 eunit --module=damage_mm_tests
```

The new tests use only fixtures. None loads real credentials or makes a network
request. TEST-only exports are enabled by the EUnit compilation profile.

Since only preview has been attempted, load the updated helper modules in the
existing node shell (no worker callback/state change):

```erlang
l(damage_mm_coinstore).
l(damage_mm_cycle).
damage_mm_coinstore:diagnose("DAMAGEUSDT").
```

For an already enabled strategy, pause it and check reconciliation before any
maintenance. Do not delete persistent state to get past an unknown order outcome.

Diagnostics perform independent read-only account, order, metadata and public
book requests. They return no credentials, signatures, response bodies or balance
amounts. `signing_self_test => passed` checks a fixed public fixture, NOT whether
your real secret matches Coinstore. Successful reads do not prove order permission.
The result includes the route type, not a public egress IP. `local_time_ms` is the
node's own clock reading, not a measurement of server skew.

Errors now retain method, endpoint, HTTP status, route type and a bounded/redacted
exchange `message` (or `msg`). An HTML/non-JSON HTTP 403 is reported as
`exchange_http_error`, not fabricated as application code 1401. There are still
no implicit POST retries. Unknown placement outcomes remain unknown.

## Resolve the actual rejection

* IP-whitelist message: authorize the public source IP actually used by this
  node's configured route. A SOCKS proxy can change that address. Keep the
  allowlist; do not replace it with unrestricted access.
* Signature failure: confirm that the stored `coinstore_api_key` and
  `coinstore_api_secret` are the matching exchange-issued pair, without copied
  whitespace, and check the host's clock synchronization. Never paste keys here.
* Generic unauthorized/empty message: the response still does not uniquely
  establish a cause. Check key validity/permissions and the route with Coinstore.
  Do not solve it by increasing exposure limits.

Default routing is unchanged: requests inherit `damage_gun:proxy_for_host/1`.
To deliberately use the node's direct route only for this adapter, with that
route's actual public IP allowlisted:

```erlang
application:set_env(damage, mm_coinstore_proxy, direct).
damage_mm_coinstore:diagnose("DAMAGEUSDT").
```

Persist `{mm_coinstore_proxy, direct}` inside the existing `damage` configuration
for restart persistence. `auto` restores inherited routing. An explicit
`{socks5, Host, Port}` is also accepted. There is no automatic direct fallback,
no proxy bypass without an operator choice, and TLS peer verification is retained.

After all read checks pass, retry the existing policy:

```erlang
damage_mm:preview("DAMAGEUSDT", MMPolicy).
```

Enable remains a separate explicit live-trading operation; this patch does not
invoke it. Local tests cannot validate the real exchange key or IP allowlist.
