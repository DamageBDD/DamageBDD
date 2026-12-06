# DamageBDD Jabber + ECAI source integration

This bundle adds actual Erlang, Sophia and browser source to DamageBDD. It is an
**opt-in, single-writer implementation for a test deployment**, not a production
certification. It does not deploy a contract, configure ejabberd, or invent an ECAI
service behind an unconfigured endpoint.

## Apply to your checkout

The installer merges two narrow hooks into your actual files. It does not replace
your `damage_http.erl` or guess the contents of your supervisor. The complete
repository, supervisor and dashboard entry file were not available in the source
snapshot used to prepare this bundle.

From the DamageBDD repository root, with this bundle extracted elsewhere:

```bash
BUNDLE="$HOME/Downloads/damagebdd-jabber-integration"
python3 "$BUNDLE/tools/integrate.py" --repo . --check \
  --patch "$HOME/Downloads/damagebdd-jabber-local.patch"
python3 "$BUNDLE/tools/integrate.py" --repo . --apply

rebar3 compile
rebar3 eunit --module=damage_jabber_tests
node --test apps/damage/test/scripts/jabber_api.test.mjs
```

The generated patch is an **alternative to `--apply`**, not a second installation
step. Do not apply the same change twice. Review `git diff` and the new files after
installation. Nothing is staged or committed automatically. Backups of edited
files are saved outside the repository and their location is printed.

The installer defaults to `apps/damage/src/damage_sup.erl`. Supply
`--supervisor relative/path.erl` for a different actual supervisor, and configure
`parent_supervisor` accordingly. It refuses collisions, symlink targets, missing
hooks and unknown layouts before changing any source. Identical re-installation
is a no-op. After editing the installed modules, subsequent differing overlays
require a normal reviewed merge rather than forced replacement.

The included `/chat` page hosts the bubble without modifying the dashboard.
To add the bubble to a known dashboard HTML/Mustache entry, use the same
`--dashboard relative/path/to/page.mustache` option during check and apply. This
inserts one local module script before a unique closing `</body>`; it does not
invent a dashboard filename. Existing Content Security Policy must permit these
same-origin scripts, styles, and the configured WSS endpoint.

## What changes

- `damage_http:trails/0`: retain existing trails and append bridge API/static trails.
- Supervisor `init/1`: retain its flags and children, append the opt-in
  `damage_jabber_sup` child. Disabled configuration adds no workers.
- Thirteen Erlang runtime modules under `apps/damage/src/`, one Sophia contract,
  a standalone chat page and browser modules under `apps/damage/priv/jabber/`.
- EUnit source, Node tests, disposable HTTP acceptance scenarios and runtime docs.
- The original design bundle remains under `docs/jabber-bridge/design/` as a
  historical specification, not a claim that every proposed feature is finished.

No existing auth UI exports, wallet imports, token economics, test execution,
NWC endpoints or feature-parser behaviour are changed.

## Enable only after validation

Copy the **settings**, not a second competing `damage` application entry, from
`docs/jabber-bridge/jabber_bridge.config.example` into the release's real
configuration. The default is disabled. Keep it disabled during compilation and
unit testing. Required deployment bindings are:

1. A compiled and reviewed `jabber_registry.aes` deployed on the intended test
   network, with its address, domain and matching `vanillae` network configuration.
   `reader_account` is a public `ak_...` address for dry-run calls; its private key
   is not used. The protected node API must allow `/v3/dry-run` to this service.
2. A dedicated ejabberd virtual host, restricted internal REST credential,
   `mod_admin_extra`, `mod_private`, OAuth `sasl_auth` and WSS. Disable alternate
   registration routes for that namespace. Verify command responses against the
   installed version before enabling effects.
3. A separate 32-byte store encryption key retrievable through
   `secrets:retrieve_decrypt/1`, and a private, dedicated absolute data directory.
   The same vault mechanism supplies the ejabberd and ECAI service tokens.
4. An actual ECAI backend implementing `damage_ecai_chat_backend`, or an HTTP
   adapter implementing `docs/jabber-bridge/ECAI_ADAPTER.md`. The three URLs are
   explicit configuration, not assumed existing ECAI endpoints.

Restart through the application's normal release process after configuring the
feature. Do not start detached processes from a request or an ad-hoc shell.

## Behaviour implemented

**Accounts.** Owner-bound unsigned registration/lifecycle transactions; exact
signed-transaction byte and network/owner verification; durable idempotency;
confirmed, complete, paginated registry snapshots; ejabberd ownership checks;
registration, suspension, resumption, credential epochs and revocation.
Credentials and conversations are encrypted in the local store, never put in
contract state. Names and owner addresses in the registry are public.

**Messaging.** Short-lived `sasl_auth` credentials, a WSS X-OAUTH2 client, resource
binding and direct text messages. Account reads distinguish chain state from
observed readiness. Existing unknown ejabberd accounts are not adopted. Routine
reconciliation never calls `unregister` or resets an existing unknown password.
Independent moderator bans are not cleared by owner resume operations.

**ECAI.** Knowledge, Chat and Hybrid modes; per-owner conversations and requests;
server-side index allowlists; explicit remote-processing consent; bounded jobs;
source excerpts; abstention when retrieval has no evidence; polling and SSE
request-state events. The AI path has no shell, payment, test-run or account-change
tools. Model output and retrieved markup are displayed as text.

## Deliberate limits and remaining work

- **BEAM compilation and EUnit have not run here.** Erlang/rebar3 are unavailable
  in the build environment. Sophia compilation, contract deployment, real AE
  dry-runs, wallet signatures, ejabberd and ECAI end-to-end tests also remain
  unexecuted. The source must pass those checks in your checkout before enablement.
- Native Jabber users can message other users through ejabberd, but a **server-side
  `ecai@...` XMPP bot is not included**. ECAI conversation currently enters through
  the browser/API gateway. No claim of native bot integration is made.
- This is a single-node, single-writer pilot: one encrypted DETS root, default
  16 MiB, maximum 1,000 accounts per complete snapshot, 10,000 bounded record
  collections, one model job at a time. It is not an HA store, distributed lease
  protocol, streaming indexer, automatic failover mechanism or planetary-scale
  deployment. Records are not automatically expired/deleted; capacity rejects
  further writes. Add an audited retention/migration process before long-lived use.
- A crash or uncertain ejabberd mutation leaves an `operation_unknown` quarantine.
  After independently proving the old remote request has settled, an operator may
  use `damage_jabber_sync:clear_unknown(Owner)` locally. This is not exposed by HTTP.
  Never clear quarantine merely to make the status green.
- Revoking one XMPP credential conservatively disconnects **all current sessions
  for that JID**. Other valid credentials can reconnect. The periodic worker also
  enforces expiry; token expiry by itself is not treated as an active-session kick.
  Before disabling/removing the bridge, revoke its credentials and drain sessions.
- Revocation is not instantaneous: confirmations, polling, queueing and external
  outages affect enforcement. Unknown in-flight writes require operator recovery;
  this release does not promise zero access during partitions.
- Only ordinary, one-signature AE accounts are accepted. GA, multisig and
  paying-for wrappers are rejected. Transactions have a contract-level deadline;
  expired/reverted submissions may still incur chain fees. Gas sizing through the
  existing transaction helper must be tested on the deployed contract.
- Operation records report preparation/submission/unknown outcomes, not a full
  per-transaction mined/reverted receipt tracker. Use account state for readiness.
  A submitted transaction is never reported as a ready Jabber account.
- The browser has no roster UI, MAM archive replay, XEP-0198 resumption or OMEMO.
  It is not an end-to-end encrypted messenger. XMPP messages are not automatically
  copied to ECAI. Knowledge sources are labelled `not_checked`, not cryptographic
  truth proofs. There is no conversation deletion/history browsing UI yet.
- Existing DamageBDD token expiry/revocation semantics are inherited. The new
  gateway does not redesign the project's authentication system. The dashboard
  must signal logout/account switch to clear the bubble immediately.

## Dashboard and wallet binding

Cookie-authenticated deployments can load `/jabber-assets/bootstrap.js` directly.
For a host application with an existing bearer/wallet abstraction, import the
component and pass the host's real callbacks:

```javascript
import { mountDamageChat } from '/jabber-assets/bubble.js';

export function attachDamageChat({ getAuthHeaders, signUnsignedTransaction }) {
  return mountDamageChat({
    authHeaders: getAuthHeaders,
    signTransaction: (unsignedTx, { networkId, owner }) =>
      signUnsignedTransaction(unsignedTx, { networkId, owner })
  });
}
// Your existing logout/account-switch handler must also do this:
window.dispatchEvent(new Event('damage-jabber-auth-changed'));
```

`signUnsignedTransaction` must return the signed `tx_...` string **without
broadcasting it**. The bridge verifies and submits the exact prepared intent.
No private key is requested by the component. Manual unsigned/signed transaction
fields are provided when no wallet callback is installed. Tokens are never saved
to browser storage by this component.

## Tests and evidence

`validation/REPORT.md` distinguishes executed checks from included-but-unexecuted
Erlang and live integration tests. Node tests run with `node --test`. Installer
checks run with `python3 tools/test_integrate.py`. The browser harness needs
Python Playwright and Chromium, uses mocked transports, and rewrites only module
import/asset URLs to Blob URLs because this environment blocks browser navigation.
It does not validate deployment routing, TLS, real SASL authentication or a chain.

The runtime feature tests use the existing DamageBDD HTTP steps. Their credentials
must be disposable: the supplied feature runner can upload report artifacts to
IPFS. Do not use production credentials or private chat content in those reports.

Suggested commit after local review and successful checks:

```text
feat(jabber): add opt-in contract account bridge and ECAI chat interface
```
