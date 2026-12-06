# Account inventory controller — native Erlang/OTP edition

This replaces the earlier Node.js/SQLite worker. **No npm, Node runtime, JS package installation, SQLite service, or browser build step is required.** The existing `/inventory/` interface is plain browser JavaScript. All server-side control, Coinstore signing, NWC transport/encryption, invoice validation and storage are Erlang.

**Integration candidate: native compilation and EUnit have not been run in the delivery environment. Live trading and wallet payments have not been tested. Keep live execution disabled until the native tests and restricted-account integration checks pass on your deployment.**

## Choose the correct patch

- `damagebdd-account-inventory-native.patch`: apply to a checkout that has NOT applied the previous inventory patch.
- `damagebdd-account-inventory-native-upgrade.patch`: apply on top of the exact earlier `damagebdd-account-inventory.patch`. It removes the worker, package manifest, `.mjs` libraries/tests and setup script and replaces the bridge.

Apply only one. Both target `apps/damage/...` and retain the same one-line route registration in `damage_accounts:trails/0`. The rest of the existing source snapshot is not modified. Other changes in your repository can require manual merging; do not force a failed patch.

```sh
PATCH="$HOME/Downloads/damagebdd-account-inventory-native.patch"
# Select the native-upgrade file instead when the old patch is already applied.
git apply --check "$PATCH"
git apply "$PATCH"
rebar3 compile
rebar3 eunit --module=damage_inventory_native_tests
```

No package-install command follows these steps. Existing DamageBDD dependencies are reused: `jsx`, `gun` through `damage_gun`, `nostrlib_schnorr`, Cowboy and OTP `crypto`, `public_key`, `ssl`, `dets`. Target OTP 26 or newer. NWC additionally needs working `secp256k1`, AES-GCM/CBC and ChaCha20 support in the deployment's OTP crypto build and the existing `nostrlib_schnorr:sign/3`, `verify/3`, `new_publickey/1` exports.

## Stop the previous implementation before switching

Do not hot-load the new `damage_inventory_bridge` over the old port-worker state. Put the old service into maintenance, disable it, stop its supervised child and perform a normal release restart with the new modules/configuration. From a trusted node console, the first two operations can be:

```erlang
application:set_env(damage, inventory_enabled, false).
supervisor:terminate_child(damage_sup, damage_inventory_bridge).
```

The upgrade patch is a **code migration, not a financial-data migration**. The new service refuses to start while legacy `inventory_database` configuration is present, or without `inventory_native_fresh_start = true`.

If the old implementation has ever handled live actions, do NOT set that flag and start an empty journal. Preserve its SQLite database, key, pending actions, payment hashes, account bindings and budget history. A reviewed migration of those records is required and is **not supplied here**. Leave the native service disabled until that migration is implemented and verified. Applying the code patch does not authorize resetting budgets or erasing unresolved actions.

For an unused old installation, remove `inventory_database` and `inventory_node_executable` from configuration, use a new `.dets` path and follow the fresh-install steps below. Do not point DETS at the SQLite file. Untracked old `node_modules` or lockfiles are not used; the patch does not delete private data or untracked files.

## Fresh installation

As the DamageBDD service OS user, create a private directory and a new 32-byte key:

```sh
escript scripts/inventory_setup.escript /var/lib/damage/inventory
cp apps/damage/priv/inventory/operator.example.json /var/lib/damage/inventory/operator.json
chmod 600 /var/lib/damage/inventory/operator.json
```

The service user must be allowed to create that directory. The script refuses to overwrite an existing key. The equivalent trusted Erlang-shell operation is `damage_inventory_store:setup("/var/lib/damage/inventory").` Do not run both for the same new directory.

Add these entries to the existing `damage` application configuration, using your actual node name and origin:

```erlang
{inventory_enabled, true},
{inventory_writer_node, 'damage@threadripper0'},
{inventory_native_fresh_start, true},
{inventory_journal, "/var/lib/damage/inventory/inventory.dets"},
{inventory_key_file, "/var/lib/damage/inventory/master.key"},
{inventory_config_file, "/var/lib/damage/inventory/operator.json"},
{inventory_origin, <<"https://YOUR-DAMAGEBDD-HOST">>}
```

`inventory_enabled` starts the service; it does NOT enable live transactions. The sample operator config has `live: false`, empty owner/relay allowlists, unconfirmed symbol increments, and `acceptRestFreshness: false`.

After `damage_sup` starts, call `damage_inventory_bridge:ensure_started().` The HTTP facade also starts it lazily on an authenticated request. The application boot source was not supplied, so no guessed boot-hook hunk is included. For automatic polling immediately after restart, add that call to your existing post-supervisor boot path. Only the configured writer node can start this service. There is no remote proxy or automatic failover.

Operator JSON is loaded at startup. Change it through a controlled restart, not an assumed hot reload. Editing policy or credentials invalidates pending approvals. Live execution rechecks operator policy and the user's current policy.

## User workflow

Open `/inventory/`, enter a DamageBDD bearer token, then enter the account's Coinstore API key/secret and optional NWC URI. These inputs are sent over HTTPS and cleared from the page after submission; credentials are never returned by the inventory API. Use IP-restricted read/trade keys with exchange withdrawals disabled. The server does not call withdrawal endpoints; API-key permission enforcement remains the exchange's responsibility.

Use a dedicated treasury NWC connection with wallet-enforced spending and fee limits. Do not connect custodial balances belonging to other users. The page intentionally uses an explicit bearer token, not cookies or query-token authentication. Do not paste tokens into shared screenshots or feature reports.

Modes:

- `observe`: balance inspection and proposals only.
- `gated`: exact, unexpired proposal approval is required for a financial action.
- `auto`: only planner-generated BTC-to-USDT replenishment can execute automatically, and only for operator-authorized accounts. User-created proposals still require approval.

NWC payments ALWAYS require explicit approval and separate acknowledgement of the external funding route. Supplying a deposit does not increase limits, reset charged usage or clear a halt.

The scheduler can sell existing exchange BTC using post-only orders when exchange USDT is below the configured band. A post-only order may never fill; there is no promise of instant conversion, profit, or listing recovery. The controller does not implement profit distribution, exchange withdrawal, unrestricted portfolio rebalancing or the managed maker's private funding API.

`DAMAGEUSDT` is protected by default through `makerSymbols`, so this controller does not independently quote against the managed maker. A symbol with existing account orders is blocked. The check cannot fence a separately operated bot/account; coordinate ownership and keep those execution paths segregated. Only controller-owned client-order IDs can be cancelled.

## Policy and accounting

The operator sample contains illustrative price/quantity increments, not verified live market rules. Confirm increments and minimum order values with the exchange before marking them `confirmed`. Both operator and account limits must permit the action. The single trade limit bounds principal quote notional; daily/lifetime usage includes a conservative fee reserve. Funding principal has its own single-payment cap and daily/lifetime budgets including fees.

Decimals use scaled integers with 18 decimal places and must be sent as ordinary decimal strings. No binary floats or scientific-notation amounts are accepted. Exchange JSON numbers are lexically preserved as text, including large IDs. Unknown schemas, fee values or order states block progress rather than being guessed.

Usage is gross submitted exposure plus fee reserves, NOT profit or net deployed capital. Cancelled or failed/unknown submissions do not automatically refund those budgets. This conservative rule prevents retry and cancellation loops from circumventing a cap. It can require operator review when genuinely unused reservations remain. There is no web button that resets financial history or clears a persistent halt.

Local REST-fetch elapsed time is checked. It is not proof of matching-engine data freshness. The operator must explicitly accept that limitation via `acceptRestFreshness`; otherwise no proposal becomes eligible for trading. Exchange UID is checked against the account's pinned identity. Coinstore UID and NWC-connection fingerprint reuse across DamageBDD accounts is rejected. Separate NWC connection credentials to the same underlying wallet cannot necessarily be recognized as the same wallet: wallet-enforced limits and dedicated connections are still required.

## Native NWC and external BTC funding

`damage_inventory_nwc` uses NIP-47 events over the existing Gun WebSocket client. It verifies wallet signatures and correlates response author, request ID and client pubkey before decrypting. NIP-44 v2 is preferred when advertised; NIP-04 is supported for older wallets. It supports one exactly allowlisted `wss` relay per connection, not arbitrary relay discovery/failover. Payloads are deliberately bounded to 65,535 plaintext bytes for NIP-44.

A `mainnet` network response is required. The supplied older DamageBDD handler reports `bitcoin` instead of the standard network name. To connect that legacy handler, first verify its node is mainnet and review its payment authorization, then explicitly pin its wallet-service public key in the trusted app environment:

```erlang
{inventory_nwc_legacy_mainnet_pubkeys, [<<"64_LOWERCASE_HEX_WALLET_SERVICE_PUBKEY">>]}
```

The default is an empty list. This exception applies only to the `bitcoin` label for those exact wallets; `testnet`, `signet` and `regtest` remain rejected. The new controller does not repair the old wallet server's authorization or ledger debit path and never calls unrestricted `cln:pay_invoice/1` directly.

Native BOLT11 validation accepts fixed-amount mainnet invoices only and checks checksum, amount, expiry and ECDSA signature against the operator-pinned funding provider's compressed public key. A wallet may support additional invoice features that this decoder does not interpret; the wallet remains responsible for routing/payment execution.

For a funding proposal, the operator must configure a `fundingRoutes` entry:

```json
{
  "provider-a": {
    "owner": "ak_YOUR_ACCOUNT",
    "venue_uid": "YOUR_NUMERIC_COINSTORE_UID",
    "enabled": true,
    "chain": "EXCHANGE_CONFIRMED_BTC_CHAIN_NAME",
    "address": "YOUR_VERIFIED_BTC_DEPOSIT_ADDRESS",
    "tag": "",
    "payee_pubkey": "66_HEX_COMPRESSED_PROVIDER_LIGHTNING_PUBKEY",
    "max_btc": "0.00001"
  }
}
```

These are placeholders, not usable addresses/keys. Use the exact authenticated exchange address and chain name. The node checks that the destination has not changed before payment. The operator also needs `nwcPayOwners` and the allowed relay list configured.

The user obtains a provider quote/invoice and enters `route_id`, `invoice`, `expected_btc` and `provider_reference`. Quote acquisition, provider settlement/refund APIs and an atomic trustless swap are NOT implemented. The provider invoice alone does not prove it promises payment to the desired Bitcoin address: the user must verify the external quote and acknowledge that risk. No direct Coinstore Lightning-deposit support is assumed.

Funding states:

```
proposed -> submitting -> paid_awaiting_deposit -> deposit_verified
                     \-> unknown (lookup/reconcile, never automatic repayment)
```

Payment success requires a matching preimage and known actual fees. `fees_paid` is optional in NIP-47; a wallet that omits it remains unresolved unless a later authenticated lookup supplies it. No zero fee is invented. NIP-47 does not provide a universal enforced fee cap here; wallet-side limits are mandatory. Actual fees above the reservation halt further account execution and are added to charged usage.

A successful payment does NOT credit exchange inventory. The user supplies the provider's transaction ID and Coinstore deposit record ID. Matching checks BTC, chain, successful/unlocked on-chain deposit state, amount, uniqueness and absence from the pre-payment deposit baseline. This is explicit user-supplied attribution to an exchange record, not cryptographic proof of the provider's delivery. A full baseline page of 1,000 records blocks funding until pagination support is added; it is not treated as complete history.

The exchange's actual available balance, not a synthetic ledger credit, determines whether later trades can execute.

## Durability, credentials and recovery

Whole per-account records are encrypted using AES-256-GCM with an owner-bound AAD. The key and journal must reside in a private service-user directory, with the key/journal mode 0600. The journal contains credentials, proposal payloads, action IDs and charged budgets. Back up the key and a consistent closed journal together; losing the key loses access to that encrypted state.

Every financial intent and its budget reservation are written and `dets:sync/1` completes before the remote call. An interrupted `submitting` action reopens as `unknown`; it is not resubmitted. After a timeout, use reconciliation. An order cancellation acknowledgement is not terminal proof; query the exchange order state. A payment with no definitive outcome keeps the account blocked.

One native `gen_server` serializes accounts. This is logical per-account isolation, not one process per account or high-throughput parallel execution. `maxConcurrentAccounts` is retained as a compatibility config field but has no parallelism effect. A slow wallet can delay other owners. Only one unresolved financial action per account is allowed.

A local exclusive lock directory prevents two writers sharing the same journal. An unclean shutdown can leave the lock and/or DETS dirty. Automatic DETS repair is disabled. Startup then fails closed: **do not blindly delete the lock or open an empty journal**. Verify the old process is dead, inspect exchange orders/payments and storage integrity, restore/recover through a reviewed maintenance procedure, then resume. This implementation is not a transactional distributed database, does not claim arbitrary power-loss recovery, and does not provide fencing across separate hosts with independent copies of the database. Deploy exactly one writer and one journal location; active-active use is unsupported.

Process status/crash formatting redacts the controller state and request message. Error responses are fixed codes, not raw exchange or wallet content. This does not defend against an administrator/root access, arbitrary Erlang shell access or debug tracing of dependency internals. Keep those privileges restricted. No treasury API is exposed as a generic user-executable Gherkin step.

## Test and rollout checklist

1. Compile and run the supplied EUnit module with the existing dependencies. The tests use offline adapters, not live credentials. The test-only private scalars 1 and 2 are public fixtures, never wallets.
2. Verify the installed `nostrlib_schnorr` interfaces, crypto support, NWC network label, authentic relay responses and provider invoice handling in an isolated environment.
3. Start with `live=false`, narrow allowlists, independent wallet limits and observe mode. Check balances and UID isolation through two separate DamageBDD accounts.
4. Confirm exchange symbol increments, fees, market-maker ownership, API schemas and authenticated deposit address before proposing live actions.
5. Review exact approvals, interruption/reconciliation, rejected payments, partial fills, cancel-state confirmation and deposit matching before granting any automatic conversion permission.

The supplied Gherkin feature is a UI smoke test only; it does not certify financial safety or protocol interoperability. See `ACCOUNT_INVENTORY_VALIDATION.md` for the precise validation performed during preparation.

## Primary protocol references

- Coinstore: https://coinstore-openapi.github.io/en/index.html
- NIP-47: https://github.com/nostr-protocol/nips/blob/master/47.md
- NIP-44: https://github.com/nostr-protocol/nips/blob/master/44.md
- BOLT11: https://github.com/lightning/bolts/blob/master/11-payment-encoding.md
- OTP `gen_server`: https://www.erlang.org/doc/apps/stdlib/gen_server.html

Protocol references informed the implementation; they are not evidence of successful live integration.
