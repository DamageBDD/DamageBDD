# Native ntfy-compatible notifications for DamageBDD

This implementation adds `/ntfy` to the **existing DamageBDD Cowboy listener**.
It does not proxy to ntfy.sh, start a Go server, create a second HTTP port, or
replace DamageBDD authentication, its scheduler, its provider registry, or its
existing webhook delivery. Dependencies are already used by DamageBDD: OTP,
crypto, JSX, Cowboy/Trails, and the existing throttle. Gun is used by HTTP tests.

**Validation boundary:** the bundle includes EUnit and real-Cowboy integration
tests, but Erlang/rebar3 were unavailable in the preparation environment. These
tests and an actual Android-device exercise must be run in your checkout before
production deployment. This is a scoped compatibility implementation, not a
claim of complete ntfy-server equivalence.

## 1. Apply without overwriting newer source modules

From the DamageBDD repository root, with this bundle extracted elsewhere:

```sh
python3 /path/to/damagebdd-ntfy/scripts/install.py "$PWD" --check
python3 /path/to/damagebdd-ntfy/scripts/install.py "$PWD" --apply
git diff --check
git diff --stat
rebar3 compile
rebar3 eunit --module=damage_ntfy_tests
rebar3 eunit --module=damage_ntfy_http_tests
```

The installer preflights every source anchor and every new-file destination. It
then makes narrow call-site edits, preserves the rest of each module, backs up
modified files under `.ntfy-backups/<timestamp>/`, and writes each file atomically.
Ordinary write failures trigger rollback of completed writes. A multi-file
installation is **not crash-atomic**; inspect the backup manifest after a machine
or interpreter crash. Do not run concurrent source editors during installation.
Re-running the installer with identical files is a no-op. It refuses to overwrite
modified ntfy modules. Backups and `.ntfy-install.lock` are local operational files,
not files to commit. Protect backups because they contain copies of your source.

The required anchors are the supplied `damage_app`, `damage_sup`,
`damage_accounts:notify_user/2`, and the runner's existing webhook call. Two
additional hooks cover invoice-processing exceptions and vault-readiness
rejections. A materially different branch produces an explicit preflight error
and no partial source edits. `--skip-optional-hooks` explicitly omits only those
two additional hooks; it does not invent replacements or silently claim them wired.

`patches/full.patch` is a complete replacement rebased on the supplied `latest-damage.tar.gz`:

```sh
git apply --check /path/to/damagebdd-ntfy/patches/full.patch
git apply /path/to/damagebdd-ntfy/patches/full.patch
```

Use the installer OR the patch, not both. `patches/integration.patch` contains only
the six existing-module edits, for review. `SOURCE_BASELINE.json` records the
uploaded archive and file hashes; it does not assert that the checkout has remained unchanged since that archive was created.

## 2. Configure the existing damage application

Merge `config/ntfy.config.example` into the existing `damage` application entry
in your release configuration. Do not replace the rest of `sys.config`. The
example is deliberately **disabled, with no credentials or account mappings**.
Make the cache directory writable only by the service account; choose a distinct
cache file per BEAM node. Enable `ntfy.enabled` after configuring scoped tokens.
Restart the release after compiling, so both supervisor children and routes are
installed. Structural settings are read at service startup.

Generate a device credential in an Erlang shell with the new modules available:

```erlang
#{token := PhoneToken, sha256 := PhoneHash} = damage_ntfy_auth:new_token().
```

Keep `PhoneToken` on the phone. Put only `PhoneHash` in the server configuration:

```erlang
#{sha256 => <<"THE_64_LOWERCASE_HEX_HASH_FROM_THE_SHELL">>,
  subject => <<"operator-phone">>,
  read => [<<"damage-system">>, <<"damage-llm">>, <<"damage-test">>],
  write => [<<"damage-test">>],
  expires => 0}
```

This is an example entry for `tokens`, not an additional top-level config key.
`expires` is an absolute Unix timestamp in seconds, or zero for no expiry. The
hash placeholder above is intentionally not valid configuration. The diagnostic
write permission can be removed after testing. No HTTP credential can publish to
`damage-system` or `damage-llm`, even when those topics appear in its write list.
Only trusted in-process publishers produce system/LLM alerts.

For account notifications, explicitly map the account's public key and any
username passed to `notify_user/2` to the same unique topic:

```erlang
account_topics => #{
    <<"ak_YOUR_ACCOUNT">> => <<"account-YOUR_UNIQUE_SUFFIX">>,
    <<"you@example.invalid">> => <<"account-YOUR_UNIQUE_SUFFIX">>
}
```

Add that topic to the correct device token's `read` list. Topic names are not
passwords; access is enforced by ACLs. Reusing one account topic for multiple
identities deliberately shares its contents, so do not do that accidentally.
Existing Damage Bearer tokens and account Basic authentication are also supported,
but grant access only to explicitly mapped account topics. They do not confer
system-topic access or infer an administrator role. Do not map nonunique labels
such as `wallet` to an account topic; use the public key instead. Account publishing is off
unless `account_publish` is enabled. Device tokens are preferable for a phone:
they can be long-lived, separately revoked, and narrowly scoped.

For hot token rotation, update the `ntfy.tokens` value in the existing application
environment and persist the same change to release configuration. New requests
use current ACLs; existing streams reauthenticate on heartbeat. This is not an
instantaneous global revocation mechanism, and a transport-blocked handler may
not run its heartbeat immediately. Changing queue/cache/probe settings requires
a notification-service/release restart. Setting `enabled => true` alone does not
start children that were omitted at boot.

## 3. Add the server in ntfy Android

Use the custom server/base URL:

```text
https://YOUR_DAMAGE_HOST/ntfy
```

Do not add a trailing slash or a topic to the server URL. Add a user for this exact
server URL with username **ntfy** and password **the complete PhoneToken**.
Subscribe to `damage-system`, `damage-llm`, and the account topic when configured.
Add `damage-test` temporarily for the smoke test below.
The corresponding topic URL is `/ntfy/damage-system`, while the app opens `/ws`
or `/json` beneath it and checks `/auth`. The same device token also works as
`Authorization: Bearer <PhoneToken>` for scripts/custom-header clients.

Enable the app's instant delivery/foreground subscription for the self-hosted
server, allow Android notifications, and check battery restrictions. This server
does not forward alerts through Firebase or the public ntfy.sh service. HTTPS and
network reachability from the phone are required; a server reachable only through
a LAN/VPN requires the phone to use that LAN/VPN. No actual Android APK or handset
was run during preparation of this bundle.

A reverse proxy must preserve the `/ntfy` prefix, forward Authorization and
WebSocket upgrade headers, and disable response buffering. See the optional
nginx fragment in `config/ntfy-nginx.conf.example`. Its upstream port is an
example, not an assertion about your listener. The default app limiter uses the
socket peer, so behind a proxy clients share that proxy's rate bucket; do not
blindly trust incoming forwarded-IP headers. The default limiter recognizes the
upstream throttle success tuple `{ok, RemainingAttempts, TimeToReset}` and
`{limit_exceeded, 0, TimeToReset}`; confirm the `damage_api_rate` scope is
configured in your deployed release. Errors fail closed with HTTP 503.

## 4. Smoke test

Set these in a shell without committing the token to source:

```sh
export NTFY_BASE='https://YOUR_DAMAGE_HOST/ntfy'
export NTFY_TOKEN='YOUR_GENERATED_DEVICE_TOKEN'

curl --fail-with-body "$NTFY_BASE/v1/health"
curl --fail-with-body -H "Authorization: Bearer $NTFY_TOKEN" \
  "$NTFY_BASE/damage-test/auth"

curl --fail-with-body -X PUT \
  -H "Authorization: Bearer $NTFY_TOKEN" \
  -H 'Title: DamageBDD ntfy connected' \
  -H 'Priority: high' -H 'Tags: test_tube,damagebdd' \
  --data-binary 'The native DamageBDD notification channel is working.' \
  "$NTFY_BASE/damage-test"

curl --fail-with-body -N -H "Authorization: Bearer $NTFY_TOKEN" \
  "$NTFY_BASE/damage-test/json?poll=1&since=all"

# Long-lived stream: interrupt after observing open/message/keepalive.
curl --fail-with-body -N -H "Authorization: Bearer $NTFY_TOKEN" \
  "$NTFY_BASE/damage-test/json?since=none"
```

Expect a JSON **object** from publishing and newline-delimited JSON **records**,
not a JSON array, from `/json`. Reconnect with `since=<message-id>` to replay only
later retained messages. The supplied `features/ntfy.feature` uses existing
DamageBDD HTTP steps, exercises the same API, and requires a dedicated staging
topic/token supplied through the existing protected execution context. Existing
HTTP-step logging may record headers/context; use a disposable scoped token for
BDD tests, review report access, and revoke it afterward.

## 5. Existing hooks and important system events

Ordinary Bearer credentials use the current `damage_auth:authenticate/2` API.
The adapter does not call the payment-aware `damage_http:is_authorized/2`
wrapper, so an invalid notification credential cannot issue an L402 challenge
or send an execution-endpoint response. Device-token handling and topic ACLs
remain unchanged.


| Existing location | Added behaviour; original behaviour retained |
| --- | --- |
| `damage_app:get_trails/0` | Registers `damage_ntfy_http` before existing catch-all routes. |
| `damage_sup:damage_jabber_base_init/1` | Adds the ntfy sub-supervisor to `Core`; retains settings/theme providers and Jabber/market-maker init wrappers. Its workers start only when ntfy is enabled. |
| `damage_accounts:notify_user/2` | Sends a generic opt-in account notice; existing logging still runs. |
| Runner before `damage_webhooks:trigger_webhooks(RunRecord)` | Sends `FinalContext` to the ntfy adapter (which reads `fail`), skips dry runs, and preserves analytics, the webhook `RunRecord` argument, and the final `RunRecord` return. Does not reintroduce legacy settlement. |
| `damage_ae` invoice-paid exception handler | Emits a critical generic invoice-processing failure; does not retry payments or alter settlement logic. |
| `damage_nsecbunker_gate:audit_result/3` | Alerts on vault sealed/integrity/key-mismatch rejection; does not change authorization decisions. |
| New optional OTP logger adapter | Emits generic unexpected Damage/ECAI supervisor-child failure alerts; excludes its own notification supervisor. |
| New process observer | Reports sustained disappearance/reappearance of configured registered processes. |

Generated alerts use ntfy `title`, `message`, `priority`, `tags`, and optionally
`click` plus a view action. Run alerts link to an existing report only when an
acceptable report hash and configured API URL are present. They do not contain
feature text, prompts, exception terms, payment preimages, credentials, response
bodies, or entire execution contexts. Existing application logging is unchanged.

`notify_user/2` retains the current redacted recipient/message-byte-count log. Its new adapter
intentionally does not guess the structure/sensitivity of arbitrary old messages.
A trusted caller may opt into explicit safe notification text:

```erlang
damage_accounts:notify_user(Username, #{ntfy => #{
    title => <<"Scheduled verification complete">>,
    message => <<"Open DamageBDD to review the result.">>,
    priority => 3, tags => [<<"white_check_mark">>, <<"damagebdd">>]
}}).
```

The `ntfy` envelope is an explicit trust boundary: the caller is responsible for
not putting secrets in its text. Unknown fields are discarded by this adapter;
external publication instead rejects unknown/unsupported fields.

For a known important event in another producer, use the fixed catalog:

```erlang
_ = damage_ntfy_events:system(schedule_failed, #{component => scheduler}),
_ = damage_ntfy_events:system(chain_unavailable, #{component => ae_node_pool}),
_ = damage_ntfy_events:system(lightning_unavailable, #{component => cln}).
```

These are documented extension calls, **not assertions that unavailable scheduler,
chain-pool or Lightning source files were patched**. The catalog also includes
`invoice_credit_failed`, `vault_unavailable`, `supervisor_child_terminated`, and
`notification_service_started`. Unknown event types are not forwarded. Metadata
is restricted to a safe component label; no raw log forwarding occurs. Repeated
catalog events coalesce for 300 seconds by default.

## 6. LLM health-check connection

**The exact current LLM health-check producer was not among the retrievable source
files.** No guessed module name, guessed health API, or new model registry is
installed. Choose one of the following integration paths, not both for the same
backend:

### Preferred: observe the existing health-check result

At the point where the current health-check loop has its final result:

```erlang
_ = damage_ntfy_events:llm_health(BackendId, HealthResult),
%% Continue the existing health-state/routing update unchanged.
```

Use a stable, nonsecret ID such as `<<"primary-llm">>`. Recognized results include
`ok`, `healthy`, `down`, `degraded`, `{error, Reason}`, `#{status => healthy}`,
`#{healthy => false}`, their documented binary equivalents, and `{ok, Result}`
wrappers. `{ok, #{models => [...]}}` is **unknown**, not automatically healthy.
Normalize another existing health contract at its producer rather than guessing.

A wrapper preserves both the result and the original exception semantics:

```erlang
HealthResult = damage_ntfy_events:check_llm(BackendId, ExistingCheck).
```

Here `ExistingCheck` is an already-bound zero-argument function in your code;
it is not a module shipped in this bundle. For example, bind a closure around
your actual existing check before passing it to the wrapper.

### Alternative: supervise calls to an existing read-only check

Configure a probe entry with your actual existing exported MFA:

```erlang
#{id => <<"primary-llm">>, category => llm,
  mfa => {your_existing_health_module, check, []},
  timeout_ms => 5000, interval_ms => 60000}
```

The example module is a placeholder and is commented out in the supplied config.
The observer calls only explicitly configured MFAs, one in-flight worker per
probe, with a deadline. It never probes arbitrary URLs from an HTTP request.
Timeouts/exceptions become `down`; results are reduced to a status before reaching
the broker. Use existing read-only health checks, not inference, spending, or
state-changing functions. Probe scheduling has the resolution of
`monitor_interval_ms` and includes `startup_grace_ms`.

By default two consecutive unhealthy observations produce one alert, repeated
identical states are suppressed, and two consecutive healthy observations produce
one recovery. Initial healthy state is silent. Initial down/unknown state alerts
after the threshold. Down → recovery → down generates a new failure, not a
cooldown-suppressed incident. Health state and cooldowns reset on broker restart;
messages remain in the retained cache. Service process presence is separately
reported to `damage-system` and must not be confused with endpoint/model readiness.

## 7. Protocol scope and operational limits

| Surface | Implemented |
| --- | --- |
| `POST/PUT /ntfy/:topic` | UTF-8 body, canonical metadata headers and `X-` variants; canonical query parameters used by Android publishing. |
| `POST/PUT /ntfy` and `/ntfy/` | JSON publish containing a topic and supported fields. |
| `GET /ntfy/:topics/json` | NDJSON live stream; `poll=1`; `open` and `keepalive` control events. |
| `GET /ntfy/:topics/ws` | JSON text frames, ping/keepalive, authenticated reconnect; subscription is registered in `websocket_init/1`, after Cowboy changes process. |
| `GET /ntfy/:topics/sse` | SSE message events with IDs; control events; `Last-Event-ID`. |
| `GET /ntfy/:topics/raw` | One-line message bodies and blank keepalives. |
| `GET /ntfy/:topics/auth` | Read ACL check for all comma-separated topics. |
| `GET /ntfy/v1/health`, `/ntfy/v1/version` | Minimal readiness/version; no user data. |
| Replay | `since=none`, `all`, `latest` per topic, Unix seconds, integer `s/m/h/d` durations, or exclusive 12-character message ID. |
| Filters | Priority alternatives, required tags, exact ID/title/message. |
| Metadata | Title, priority 1–5 and named aliases, tags, HTTP(S) click/icon, JSON view actions, external attachment URL, markdown flag, cache flag. |

Not implemented: hosted ntfy web UI, account/token-management HTTP APIs, topic
reservation/billing, message deletion/editing, delayed delivery, uploaded-file
hosting, email/SMS/phone forwarding, HTTP/broadcast action buttons, UnifiedPush,
Firebase/APNs integration, upstream federation, or every abbreviated ntfy header
alias. Unsupported publish options fail instead of reporting a fake success.
External attachment/icon URLs are passed to clients, never fetched by DamageBDD.
HTTP and broadcast actions are intentionally excluded; JSON `view` actions are
supported. There is no automatic public-topic fallback or anonymous publish/read.

The cache is a node-local DETS store with private ETS read indexes, retention and
count limits. Default retention is 24 hours / 2,000 messages across all topics.
A cacheable HTTP publication is persisted and synced before its success response
and live fan-out. A timeout can still mean the write committed: HTTP retries may
create another notification. There is no publish idempotency-key guarantee.
Replay plus live registration is serialized to avoid a replay/subscription gap.
Unknown/expired cursors replay the retained window; clients must deduplicate IDs.
`cache=false` is ephemeral and has no restart/reconnect guarantee.

Internal business hooks are **best-effort, bounded asynchronous enqueue**, not a
transactional outbox tied to settlement or BDD execution. They return without
waiting for disk/network delivery and may be dropped on admission overload,
notification-process failure, invalid metadata, or an expired queue lease. This
keeps notification failures from breaking the original operations. Retained
history does not reconstruct events lost before persistence. Critical operational
coverage still needs an independent monitor for a dead/unreachable Damage node.

The broker bounds queued work, subscriber count and pending messages per
subscriber. It disconnects overloaded consumers so retained messages can be
replayed. Socket/proxy buffers and the shared listener's overall connection
limits remain transport concerns. Readiness becomes false after a store error;
repair the storage and restart the service. An invalid/unopenable cache fails
startup when the feature is enabled. It never silently falls back to volatile
storage. `cache_file => memory` is explicitly for tests/ephemeral deployments.

Inspect node-local counters in the Erlang shell:

```erlang
damage_ntfy:status().
%% #{ready => true, messages => N, subscribers => N,
%%   queued => N, queue_rejections => N}
```

The store contains plaintext notification content with mode 0600; this is not
end-to-end encryption. Use TLS, safe alert content, appropriate backups and a
private service-owned directory. Never share a DETS file between nodes/processes.
This implementation targets modest operational notification volume: synchronous
DETS writes and bounded cache scans are not a cluster-wide high-throughput bus.
Pin publishers and subscribers to the same owning node, or design a shared event
store before load-balancing `/ntfy` across independent nodes. Reusing cluster-wide
topic names alone does not replicate history or subscriptions.

## References checked for compatibility

- Upstream server: https://github.com/binwiederhier/ntfy
- Subscription protocol: https://docs.ntfy.sh/subscribe/api/
- Publishing and event metadata: https://docs.ntfy.sh/publish/
- Phone setup: https://docs.ntfy.sh/subscribe/phone/
- Android publish/poll/auth implementation:
  https://github.com/binwiederhier/ntfy-android/blob/main/app/src/main/java/io/heckel/ntfy/msg/ApiService.kt
- Android WebSocket implementation:
  https://github.com/binwiederhier/ntfy-android/blob/main/app/src/main/java/io/heckel/ntfy/service/WsConnection.kt
- Existing rate-limit API contract: https://github.com/lambdaclass/throttle
- Cowboy loop lifecycle: https://ninenines.eu/docs/en/cowboy/2.21/guide/loop_handlers/

These references informed the protocol subset. They are not a certification of
compatibility with every Android version or of a full ntfy server implementation.
