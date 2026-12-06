# ECAI external-service configuration

Flight Routing v3 moves the OpenSky integration and public-origin setting into
**ECAI → Settings → External services** (`/dashboard#external-services`). This is
node-wide administration, not an account-owned provider connection. Existing AI
provider and compute-provider settings are not rewritten by this upgrade.

## Configure through the dashboard

After installing, compiling and restarting the application once, sign in with a
managed DamageBDD node-administrator account. Open External services. Choose
OAuth2 client credentials, enter the client ID, select **Store a new / replacement
secret**, enter the client secret, set the interval, and enable observations only
with the required permission confirmed. Click **Save & apply**.

Permission confirmation records the operator's assertion; the software does not
obtain or verify a licence. Public display and redistribution must be covered by
the provider agreement. See the retained provider/source notes in
`FLIGHT_TRAFFIC_SOURCES.md`.

**Keep saved credential** never requires re-entering the secret. An empty field
with Keep selected leaves it unchanged. Replace requires a nonempty new value.
Unlink is explicit and confirmed in the UI. Changing the client ID or switching
from OAuth2 requires replacing or unlinking its previous credential; an old key
is never silently assigned to a new identity. Anonymous access is an explicit
mode, never an OAuth2 failure fallback.

The adapter-status Refresh button reads local status. It does not contact the
provider. A configured credential indicator means a reference is saved; it does
not prove that the vault is unlocked or that the provider accepts the key.

## Configuration and persistence

There is one configuration path, with this precedence:

1. A persisted dashboard revision, when present and valid.
2. `application:get_env(ecai, external_services, #{})`, read at registry startup.
3. Disabled built-in defaults for fields omitted from the deployment baseline.

Deployment configuration is an Erlang map in the existing `ecai` entry of your
`sys.config`. Merge the example rather than adding a second `ecai` entry:

```erlang
{ecai, [
    {external_services_admin_enabled, true},
    {external_services_admin_accounts, []},
    {external_services, #{
        opensky => #{
            enabled => false,
            license_confirmed => false,
            auth_mode => oauth2,
            client_id => <<>>,
            credential_ref => <<>>,
            poll_seconds => 120
        },
        flight_demo => #{
            public_origin => <<>>
        }
    }}
]}.
```

A complete example is installed at
`apps/ecai/priv/config/external_services.example.config`. That file is a sample;
the installer does not silently activate it or rewrite your deployment config.
The existing `{flight_demo_enabled, true | false}` application setting still
controls whether the flight application runs. It is not an OS environment switch.

`external_services_admin_accounts = []` admits all eligible managed DamageBDD
node administrators. A nonempty list restricts that set; it cannot grant node
administration to another account. `external_services_admin_enabled = false`
disables this settings HTTP API without changing the already configured feed.
These are trusted deployment settings, not browser-editable fields. Code-learning
administration does not need to be enabled to use this separate settings page.

The registry writes only non-secret configuration and a vault reference to:

```text
<ecai_paths:state_dir()>/external-services/settings.json
```

It uses a private subdirectory (0700), a synced temporary file (0600), and an
atomic rename. Revisions reject concurrent stale updates with HTTP 409. A corrupt,
unsupported, unreadable or unsafe saved file stops registry startup instead of
silently enabling a deployment baseline. Check startup logs and restore a known
good snapshot; no saved settings are automatically discarded.

Dashboard overrides are node-local and survive restarts. This implementation is
not a cluster-wide settings replication mechanism. A change to `sys.config`
requires the normal deployment restart and will not override an existing saved
revision. Use the dashboard for normal edits. To intentionally return to the
baseline, stop the application, back up and move the override file out of this
location, then start the application with the reviewed baseline. Never delete the
secret vault as part of this reset.

## Secrets

Plaintext client secrets are accepted only as a write-only admin POST field. The
registry stores them through the existing DamageBDD APIs:

```erlang
secrets:encrypt_store(node, Reference, SecretBinary),
secrets:sync().
```

The namespace is `ecai-external/opensky/<reference>`. Each replacement creates a
fresh random reference. The settings file never contains the plaintext secret;
GET responses do not return the secret, OAuth access token or vault reference.
Public flight endpoints return only observations/status, not administrator
configuration. Error messages and process status formatting redact sensitive
request/state fields. Proxy, APM or request-body logging must also be configured
not to record credential POST bodies; the application cannot control those
external logging systems.

A deployment may point to an existing node-scoped vault entry, for example
`<<"ecai-external/opensky/deployment">>`, after secure provisioning through your
existing vault workflow. Put that reference and the client ID in the baseline,
not a plaintext `client_secret`. Baseline plaintext-secret fields are rejected.
Do not put secrets in Git, shell history, examples or browser storage.

Unlinking removes the active reference; it is not provider-side revocation and
does not erase older vault entries. Prior references are retained so backups are
not silently invalidated. Revoke retired credentials with the provider and use
your existing vault lifecycle/retention procedure for cleanup. Backups need both
the settings references and the separately protected vault/key material.

## Live reconfiguration

A successful save durably commits the new revision and publishes a new in-memory
configuration generation. The traffic process then cancels its pending timer and
worker, clears the cached OAuth token and observations, and schedules the next
permitted fetch. A response from a superseded generation is discarded even when
it arrives after cancellation. Registry restart also creates a new generation,
even if the persisted revision number has not changed. Public reads re-check the
current generation and permission gate before exposing a snapshot.

Disabling the feed or withdrawing permission prevents new provider requests and
hides its previous observation snapshot immediately on public reads. An HTTP
request already transmitted cannot be unsent; worker cancellation stops further
local processing and old results cannot become the current snapshot.

Saving settings does not reset the current request cooldown or a received
Retry-After delay. This prevents repeated administrator saves from acting as a
provider-refresh bypass. Poll intervals are validated, not silently clamped:
OAuth2 120–86,400 seconds; anonymous 900–86,400 seconds. These are this adapter's
conservative limits, not a guarantee of provider entitlement. Actual quota/error
responses still control backoff. Runtime cooldowns are in-memory and restart with
the traffic process; the provider remains authoritative for quotas.

## Origin and proxy settings

`external_services.flight_demo.public_origin` is an optional exact HTTP(S) origin,
for example `<<"https://ecai.example">>`. No path, query, fragment, credentials or
trailing slash is accepted. A non-default port may be included. The field is
available in the dashboard as **Public origin** and applies to the flight APIs
and the settings endpoint's origin check.

A wrong configured origin can block browser access to the settings themselves.
Restore the correct saved configuration using a trusted operational procedure,
or use an authenticated non-browser client without an Origin header. This does
not bypass authentication: every mutation still requires a valid explicit bearer
belonging to an authorized managed node administrator.

The public flight handler retains its public/same-origin policy. The admin
handler is separate: cross-site Fetch Metadata is denied, HTTP reads require an
administrator, and writes authenticate the exact bearer token with no cookie
fallback. It never grants authority based on an account ID in a request body.
Forwarded headers do not automatically establish a trusted public origin.

## Migration from v2

The following operating-system variables are **no longer read** by the native
flight service. They are not imported automatically:

| Old variable | ECAI setting / action |
| --- | --- |
| `ECAI_FLIGHT_TRAFFIC_ENABLED` | `external_services.opensky.enabled` |
| `ECAI_OPENSKY_LICENSE_CONFIRMED` | `external_services.opensky.license_confirmed` |
| `ECAI_OPENSKY_CLIENT_ID` | `external_services.opensky.client_id` |
| `ECAI_OPENSKY_CLIENT_SECRET` | Write-only secret field → encrypted vault reference |
| `ECAI_OPENSKY_POLL_SECONDS` | `external_services.opensky.poll_seconds` |
| `ECAI_FLIGHT_PUBLIC_ORIGIN` | `external_services.flight_demo.public_origin` |

The old standalone ECAI application keys `flight_traffic_enabled`,
`flight_traffic_license_confirmed` and `flight_demo_public_origin` are also replaced
by the nested registry settings. Move a required public origin into the new
baseline before the first restart. Enter existing provider credentials through
the admin page or provision a scoped vault reference. Verify the saved revision
and adapter status, then remove obsolete environment/service definitions.

**A v2 environment-only feed will be disabled after upgrading until the new ECAI
configuration is populated.** This is intentional: credentials are never guessed,
automatically imported, or exposed to a migration page. Other services' existing
configuration (LLMs, compute providers, payment providers) remains unchanged.

## API

```text
GET  /ecai/admin/external-services
POST /ecai/admin/external-services
```

Both require a server-authorized node administrator. POST additionally requires
an explicit OAuth bearer and JSON, with a 16 KiB body limit and a bounded read.
A typical non-secret update body is:

```json
{
  "revision": 0,
  "secret_action": "keep",
  "config": {
    "opensky": {
      "enabled": false,
      "license_confirmed": false,
      "auth_mode": "oauth2",
      "client_id": "",
      "poll_seconds": 120
    },
    "flight_demo": {"public_origin": ""}
  }
}
```

For replacement, use `secret_action: "replace"` with a `client_secret` field in the
same authenticated POST. For unlinking, use `"clear"`. Never include a caller-
selected `credential_ref`; the API rejects it. All settings responses use
`Cache-Control: no-store`. Changes do not issue external commands, create provider
accounts or validate a provider licence.

## Tests and deployment verification

See `validation.json` for executed checks and their exact scope. Python/reference
and Chromium component checks do not establish that Erlang, Cowboy, OAuth or the
vault ran. Native tests are provided for configuration validation, persistence,
redaction, vault failure, revision conflicts, revocation, restart generations,
worker cancellation, cooldown preservation and node-admin policy.

On the complete application checkout, in a test node:

```sh
rebar3 compile
rebar3 eunit --module=ecai_external_services_tests
rebar3 eunit --module=ecai_external_services_http_tests
rebar3 eunit --module=ecai_flight_traffic_tests
rebar3 eunit --module=ecai_flight_tests
```

The EUnit vault double lives only under `test/`; it is deliberately not an
implementation of encryption. Production uses the pre-existing `secrets` module.
The localhost Python preview is disconnected by default and does not offer
provider administration or accept production credentials. Configure live traffic
in ECAI, not in the standalone preview.
