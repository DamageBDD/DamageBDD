# DamageBDD branding and account exchange connections

## Scope

Apply on top of the visual-allocation and dashboard-startup fixes. This patch adds a
connection-only account workspace, not a migration of the live market makers to
user accounts. Node-wallet allocation remains node-admin-only. The node's existing
Coinstore keys, enabled flags, policies, order journals and unresolved submissions
are untouched. The ECAI paper engine is unchanged.

The default logo is the existing `apps/damage/priv/static/img/logo.png`, served at
`/static/img/logo.png` (the same default in `damage_dashboard:logo_image/0`). No new
logo asset or visual imitation is created.

## Install and load

```bash
git apply --check "$HOME/Downloads/damagebdd-mm-account-connections.patch" &&
git apply "$HOME/Downloads/damagebdd-mm-account-connections.patch" &&
bash scripts/test_mm_account_connections.sh
```

Optional browser fixture tests (no real exchange):

```bash
python3 scripts/test_mm_account_connections_ui.py
```

For runners blocking all URL navigation, `DOM_FIXTURE=1` runs the DOM/events with
mocked transport and fetch. That mode does not test TLS, sessions, routing or CSP.

After compiling and passing local tests, restart using the updated build. This is
a recommended clean deployment because both a stateful inventory controller and
new HTTP routes are involved. Preserve existing journals, owner pins, routing
configuration and the paused BTC worker. Do not hot-replace stateful code or
restart live strategies merely to repair a logo.

A controlled deployment can load the changed modules after quiescing the relevant
inventory writer and rebuild Cowboy dispatch with the project's normal route
refresh. Compilation alone does not update the loaded modules or routing table.

## Workspace and endpoints

* `/dashboard/account/exchanges`: public presentation shell; every account-data
  request authenticates server-side. Uses the existing browser session, never
  a pasted bearer token or a node credential.
* `GET /api/account/exchanges/coinstore/status`: minimal connection metadata.
* `POST /api/account/exchanges/coinstore/connect`: only `api_key`, `api_secret`
  and the true `permissions_acknowledged` flag.
* `POST /api/account/exchanges/coinstore/disconnect`: empty JSON object.
* `/dashboard/node/allocation`: unchanged admin boundary. Unauthorized page loads
  return a branded 403 page linking to account setup or sign-in. Admin API requests
  still return HTTP 403 `node_admin_required`; an API key cannot grant that role.

The main dashboard sidebar has a **Connections / My exchange connection** entry.
Node treasury navigation has a **My exchange** link too.

The API owner comes from `damage_auth:authenticate/2`, never JSON input. POSTs also
require the normal custom action header/origin checks and an account-owner header
matching the authenticated account. The latter detects session switches since
review; it does not select the owner. No CORS relaxation is introduced.

Wallet-proof browser sessions receive only three new connection-management routes.
This is authority over explicitly supplied exchange credentials, not over a stored
Aeternity key, node wallet or trade executor. Existing wallet-mode blocks on node
administration, transactions and NWC remain. No global `node_admin` grant changes.

## Behaviour and limitations

On a successful authenticated status indicating no saved key, the form appears
automatically. Failed auth or unavailable inventory storage is **not** interpreted
as an empty connection. Keys are masked inputs, cleared after submission/error and
on page exit, never returned or saved in browser storage. HTTPS is required by the
credential-entry UI; terminate TLS securely and retain secure session cookies.

Verification uses the existing inventory Coinstore snapshot and pins the exchange
UID. Existing cross-owner UID and unresolved-action guards remain. Credentials are
saved through `damage_inventory_store` with its owner-bound AES-GCM record format;
this patch introduces no second credential database.

Saving/rotating keys pauses that account before the durable command completes.
It does not enable trading, widen policy limits or turn on the operator's live
allowlist. Disconnecting leaves the UID pin and pause in place; it does not revoke
the key at Coinstore. Key changes are refused while the account has unresolved
actions. The form recommends read-only keys for initial setup and disabled
withdrawal/transfer permissions with IP restrictions. The exchange account identity
is verified; API permission flags are NOT verified, and the response says so.

Server-side encryption protects stored records, not against a node operator with
runtime access to decryption. A trading-enabled key delegates real trading ability.
Do not describe it as non-custodial or legally exempt merely because withdrawals
are disabled.

Existing account inventory automation is separate from the node maker. This patch
does not implement a shared exchange-account writer/reservation coordinator. Do
not run both writers on the same Coinstore UID, or migrate the existing blocked
BTC intent into an account journal. That requires a separate migration.

## Operator prerequisites: existing native inventory service

Reuse the existing configured service. Check the non-secret environment entries:

```erlang
#{enabled => application:get_env(damage, inventory_enabled),
  writer => application:get_env(damage, inventory_writer_node),
  journal => application:get_env(damage, inventory_journal),
  key_file => application:get_env(damage, inventory_key_file),
  config_file => application:get_env(damage, inventory_config_file)}.
```

Do not print or paste the encryption key or API credentials. If the service is
unconfigured, the UI reports `disabled_or_not_writer`/unavailable; configuring an
operator-approved encrypted store is necessary before account setup can save keys.

For a genuinely new native deployment only, use
`priv/inventory/connections-only.example.json`: live/auto allowlists empty, all
spending caps zero, both trading symbols protected and rule confirmation false.
No example configuration is installed or enabled automatically.

The existing store's trusted-shell `damage_inventory_store:setup(Dir)` creates a
private directory and master key, refusing to overwrite an existing key. Set
`inventory_journal` to a private DETS path in that directory, `inventory_key_file`
to that generated key, and `inventory_config_file` to a private copy of the
connections-only configuration. Persist `inventory_enabled = true`,
`inventory_writer_node = <this exact Erlang node atom>`, and the required
`inventory_native_fresh_start = true` attestation only after confirming this is not
a legacy SQLite migration. The native bridge also refuses an existing
`inventory_database` setting. Restart on the designated writer with that reviewed
configuration. No default paths or keys are guessed by this patch.

Never delete `.writer-lock`, a journal or master key as a generic recovery step.
An unclean shutdown of the existing store requires operator verification that no
writer remains before its lock can be addressed. This patch does not change that
existing storage lifecycle.

## Validation and boundaries

The source bundle includes 15 new EUnit cases covering the credential schema,
owner mapping, pause-on-connect, UID pin conflicts, unresolved actions, secret
redaction, disconnect and the narrow wallet-session route list. It fixes one
pre-existing test fixture calling `damage_wallet_policy:allowed/5` instead of
checking three `allowed/3` calls, and separates request/startup timeouts in an old
browser fixture so a request-timeout test does not create a module-load race.

Local validation results are recorded in VALIDATION.md. No live credential,
exchange order, node-wallet reservation or transfer was used during development.
