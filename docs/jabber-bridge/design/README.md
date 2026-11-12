# DamageBDD Jabber Bridge — implementation contract

Status: proposed design and acceptance contract. This package does not implement or
install a running bridge. No live ejabberd, Sophia or ECAI integration tests have
been run. The OpenAPI paths are proposed new DamageBDD paths, not assertions about
currently deployed endpoints.

## Scope

A contract-governed Jabber account service, an ejabberd reconciliation worker, and
a DamageBDD + ECAI chat bubble. "Contract" has two meanings here: a Sophia registry
for identity/entitlement and DamageBDD Gherkin contracts for observable behaviour.

Use one server-configured XMPP virtual host and one registry per host for v1.
The authenticated DamageBDD principal is authoritative for every HTTP request.
The service must never accept an owner, private key, registry address, API host or
arbitrary provider URL from ordinary request JSON.

## Authority boundaries

- Sophia registry: owner, canonical localpart, lifecycle, owner-enabled flag,
  operator block, authorised capabilities, auth epoch and monotonic revision.
- ejabberd: XMPP authentication, live sessions, presence, roster and message archive.
- Bridge store: canonical-chain projection, bindings, durable jobs, observed state,
  operation status, encrypted temporary credentials, and redacted audit events.
- ECAI: access-controlled retrieval, source references and model-backed conversation.
- Browser: presentation, wallet approval, and short-lived user credentials only.

Do not put passwords, password hashes, OAuth tokens, prompts, private corpus names,
chat transcripts, email addresses or inference-provider keys on-chain. A plaintext
JID-to-wallet binding is public; disclose that before signing. Hashing a predictable
JID alone is not a privacy mechanism. A privacy-preserving commitment design would
be a separate protocol, not an implicit property of this registry.

## Proposed Sophia registry

Fixed configuration: network ID, registry contract, XMPP domain, operator and policy
administrator. All administrative and owner roles must be enforced in the contract,
not only by the HTTP bridge.

Account state:

    owner: address
    localpart: string
    lifecycle: Active | Revoked
    owner_enabled: bool
    operator_blocked: bool
    capabilities: list(string)
    auth_epoch: int
    revision: int

Optional paid access should be an explicit entitlement/lease extension; it is not
needed for the first release. Never gate ordinary chat by a fresh chain transaction
per message.

Proposed entrypoints (an interface, not compiled Sophia):

    register(localpart)
    set_owner_enabled(expected_revision, enabled)
    revoke(expected_revision)
    bump_auth_epoch(expected_revision)
    set_operator_block(localpart, expected_revision, blocked)
    set_capabilities(localpart, expected_revision, capabilities)
    get_account(owner)
    get_by_localpart(localpart)

register derives owner from Call.caller and grants only configured baseline rights.
Owner operations must derive the account from Call.caller. Policy operations require
the configured operator/admin role. A user cannot self-grant paid capabilities or
clear an operator block. Every effective change increments revision. Access-removing
changes also increment auth_epoch. Reject stale expected_revision values.

For v1, allow one immutable localpart per owner, with ASCII canonical grammar
[a-z0-9][a-z0-9._-]{2,31}. Enforce the same grammar and reserved-name list in both
the contract and bridge. Refuse noncanonical input rather than silently rewriting a
wallet's requested identity. Reserve bot/admin/system names. A revoked localpart
remains tombstoned and cannot be reissued or transferred to another owner. Recovery
and identity transfer need a separately reviewed protocol.

Emit enough versioned events to reconstruct the public account state. Events must
contain no credentials. Runtime error and "synced" status do not belong in the
ownership registry: the chain cannot itself prove ejabberd applied a change.

## Registration and mutation flow

1. Authenticate and authorise the DamageBDD principal. Rate-limit requests.
2. Validate canonical localpart, local policy and the managed-vhost namespace.
3. Persist an idempotent intent bound to principal, network, registry, exact action,
   arguments, expected revision, expiry and request hash.
4. Return an unsigned transaction for wallet signing. In explicitly configured
   custodial deployments, a separately authorised signing adapter may sign; never
   silently fall back from wallet mode to a node-owned signing key.
5. On signed submission validate the exact intent and transaction before broadcast.
   A submitted or mined transaction alone is not proof of account usability.
6. A canonical-chain reader observes the transaction's successful execution and
   applies the configured confirmation policy.
7. Atomically update the durable desired-state projection and enqueue a reconcile job.
8. Provision/verify ejabberd. Mark usable only after fresh policy and observed state
   agree. Report pending, conflict, blocked and error states honestly.

Direct owner transactions submitted outside the HTTP API must still be discovered
by the chain reader. The preflight availability check is not a reservation or proof
of ownership; the contract arbitrates canonical registration.

## Reconciliation

Use durable storage (for example, configured Mnesia disc copies or an existing
transactional database), not ETS as the only job/checkpoint store. ETS can cache
verified projections. Persist block hash, height, transaction/log position and schema
version. Traverse all required pages; reaching a page limit is incomplete, not success.

Deduplicate canonical events using network + contract + block/transaction/log identity.
Serialize changes per canonical JID, with a single active provisioning writer and a
fenced ownership/failover design. Do not assume a database lease alone fences a remote
ejabberd HTTP request. Resolve ambiguous in-flight writes before allowing a successor
to issue conflicting operations. Recheck desired revision before and after side effects.

Desired active + absent account: register with a strong random independent credential,
then verify. Persist recoverable encrypted provisioning state before invoking register,
so an uncertain result can be resolved without claiming an unrelated existing account.

Desired active + existing bridge-owned account: inspect current observed state; do not
reset the password merely because a reconciliation runs. Only clear bridge-owned bans;
an independent operator/moderation ban is not drift to undo.

Desired suspended/revoked: deny new bridge sessions, revoke tracked tokens, ban and
verify session disconnection. This is not permanent deletion. Expiry/token revocation
must not be assumed to terminate an already-authenticated connection; implement and
test explicit session enforcement.

Unknown existing JID: return ownership_conflict. Do not adopt, reset, ban or delete it.
Use a dedicated vhost with public/in-band registration disabled and an explicit import
procedure for existing accounts. This reduces but does not eliminate crash-recovery
ownership ambiguity.

Periodic anti-entropy reconciliation supplements event wake-ups. Use bounded backoff
with jitter, retry classification and a dead-letter/operator queue. A timeout is an
unknown outcome, not proof a write failed. Operation keys include JID, revision and
action; reread current desired state instead of replaying an obsolete action blindly.

On chain outages, prohibit new grants and credentials after the freshness budget;
continue known revocations and local access-expiry enforcement. Never infer deletion
from a missing/incomplete chain page. Reorg handling invalidates orphaned grants and
recomputes desired state. It cannot undo messages already disclosed; the confirmation
policy and maximum revocation latency must be explicit deployment choices.

Permanent purge is a separate authenticated, re-confirmed operation after revocation
and a configurable recovery/retention period. Retain the identity tombstone. Document
which ejabberd archives and ECAI conversations are retained or erased and verify it.
Do not equate unregister success with deletion of copies held by recipients.

## ejabberd adapter

Use internal mod_http_api with narrowly allowed commands. Never expose a generic
"execute ejabberd command" endpoint. Use verified HTTPS off-host; loopback-only HTTP
may be used behind a trusted local deployment boundary. Configure the host and port
server-side and explicitly set damage_gun transport rather than inferring TLS from
an unusual port.

Pin and probe the installed ejabberd/API version. Normalise HTTP status and the
command-specific result body; a 2xx response alone is not the success predicate.

Initial commands: register, check_account, ban_account, unban_account, get_ban_details,
change_password, oauth_issue_token, oauth_revoke_token, and the installed version's
session-inspection/disconnection commands. Keep unregister out of the routine sync
role; give the separately audited purge worker that permission only.

Modern ban_account semantics (documented as improved in ejabberd 25.08) use private
storage to block login and kick sessions, requiring mod_private. Do not apply older
random-password-ban assumptions to a newer deployment. Test the installed backend.

A browser XMPP session uses a short-lived ejabberd-issued token with sasl_auth scope
and X-OAUTH2 over WSS. It is not the DamageBDD bearer token and never has admin scope.
Validate client X-OAUTH2 interoperability. Ordinary XMPP clients without that support
may use a separately configured native credential flow; never reuse the DamageBDD
password or derive a password from a public wallet/JID/hash.

The account management UI may offer password rotation for native clients as a later
explicit workflow, with recent authentication, secret redaction, revocation checks and
no plaintext durable storage. Browser sessions must not rotate the global account
password on each connect.

## Shared conversation gateway

Browser ECAI bubble -> same-origin authenticated conversation API -> gateway.
Native Jabber client -> dedicated ecai bot JID -> XMPP ingress -> the same gateway.
Human-to-human conversations remain in ejabberd and are not automatically AI input.
The native bot can expose read-only /knowledge, /chat and /hybrid commands plus
/help. Bind the selected mode to the authenticated sender/conversation; a command
never grants a missing capability or authorises a side effect.
The browser's Messages tab uses an XMPP client over WSS; the ECAI tab can use the
same-origin HTTP/SSE API without exposing XMPP administrative credentials.

Start with a dedicated bot account, not a privileged service that can impersonate
all users. Derive a native user's bare JID from the authenticated XMPP routing context,
resolve its registered owner, and authorise on every message. Never trust owner IDs
or provider destinations in stanza bodies. An unlinked federated JID is not a
DamageBDD principal and gets no private-corpus access. Linking requires proof of
control of both identities.

Deduplicate live requests using authenticated sender + conversation + origin/request
ID and payload hash. Reject reused IDs with changed payload. Ignore bot echoes, archive
replays and carbon/forwarded copies as triggers for new inference. Transport delivery
acknowledgement is not proof of model completion or exactly-once execution.

Modes:

- knowledge: retrieval only, with retained source identifiers and excerpts; no
  generated answer disguised as retrieval. Empty results produce abstention.
- chat: conversational inference with provider/model disclosed and generation labelled.
- hybrid: ACL-filtered ECAI retrieval followed by conversational synthesis. Distinguish
  source integrity from factual correctness of the generated answer.

All retrieval filters come from trusted principal and capability state. Intersect
user-selected indexes with authorised indexes. Enforce destination/remote-processing
policy before any private text reaches a provider. Reauthorise when reading history,
streaming results, citing a source or delivering an asynchronous response, not only
when a job is enqueued. Maintain conversation ownership in durable storage.

Treat documents and model output as untrusted content. Render text safely; no model
HTML injection. Source references must come from retriever results, not arbitrary
model-generated URLs. Initial release has no AI-triggered execution permissions.
A future "run this feature" flow requires a separately approved action, immutable
arguments, allowed target scope, cost cap and one-shot approval. Prompt text is not
approval, and a retrieved instruction must never create an approval.

The ECAI service and selected model provider receive plaintext addressed to the bot.
Do not promise end-to-end encryption against a service that must process that text.
Encrypted native clients require the bot to be a supported recipient, or an explicit
unsupported-encryption response; never silently downgrade.

Missing retrieval backend: ECAI_UNAVAILABLE. Missing chat provider: AI_UNAVAILABLE.
Do not simulate a successful answer or silently change provider on failure.
A timeout may leave an external request with an unknown outcome; retain request
identity and offer status lookup, not an automatic chargeable retry.

## ECAI adapter boundary

The supplied source snapshot does not contain the concrete ECAI chat/retrieval modules.
Bind to the actual deployment through a small server-side adapter rather than inventing
current function names or assuming /ecai/ws/ has a chat wire protocol.

Proposed callbacks:

    capabilities(Principal) -> {ok, Capabilities} | {error, Reason}
    retrieve(Principal, Query, Options) -> {ok, Sources} | {error, Reason}
    converse(Principal, Messages, Sources, Options) -> {ok, Answer} | {error, Reason}

Principal is created by trusted authentication code, not deserialised from the user's
request. Options carry allowlisted corpus IDs, remote-processing policy, timeout,
output budget and request identity, never arbitrary callback modules or URLs.

## Bubble UX

A persistent accessible launcher opens an ECAI / Messages / Account panel. Show actual
connection status, JID, chain confirmation and ejabberd sync independently. Display
source cards, provider/model, request progress, cancellation outcome and error recovery.

Registration: choose handle -> review public identity binding -> sign -> confirm -> sync
-> ready. A submitted transaction must not render "Account ready". Account actions:
copy JID, inspect sync state, request resync, revoke sessions, suspend/resume, and begin
separate permanent-deletion flow. Disable actions based on server capabilities, while
still enforcing them server-side.

Use same-origin session cookies/CSRF controls for the gateway and strict Origin checks
for WebSocket upgrades. Never put auth tokens in URLs or localStorage. Clear user data,
streams, in-memory tokens and XMPP resources on logout/account switch. Provide keyboard
navigation, focus restoration, mobile layout, reduced-motion support and live status.

## Suggested repository integration

    apps/damage/priv/contracts/jabber_registry.aes
    apps/damage/src/damage_jabber_http.erl
    apps/damage/src/damage_jabber_registry.erl
    apps/damage/src/damage_jabber_sync.erl
    apps/damage/src/damage_jabber_store.erl
    apps/damage/src/damage_ejabberd.erl
    apps/damage/src/damage_jabber_sessions.erl
    apps/damage/src/damage_jabber_bot.erl
    apps/damage/src/damage_chat_gateway.erl
    apps/damage/src/damage_chat_http.erl
    apps/damage/src/damage_ecai_chat_backend.erl
    apps/damage/priv/static/js/damage-chat-bubble.js
    apps/damage/test/damage_jabber_SUITE.erl
    apps/damage/test/damage_chat_gateway_tests.erl

Paths are proposed; confirm current repository layout before adding routing, supervision
or UI imports. Register the new REST resources with Trails and supervise the chain reader,
durable job workers, session controller and bot. Keep the UI adapter separate from wallet
export names: expose the existing application's authenticated principal and signing
callback through its actual current interface.

The provided damage_ae exposes contract_call_prepare_tx/5. Its wait_tx/1 wrapper polls
transaction info; do not treat that as a confirmation-depth/reorganisation policy.
The provided damage_gun supports raw replies and verified TLS. Decode untrusted JSON
with binary keys; its decode=json helper currently requests atom labels. The provided
NWC gateway demonstrates delegation to damage_http:is_authorized/2, but reuse the
current deployed auth path and explicitly require a validated public_key result.

Do not copy the NWC ledger's bounded recent-event scan as a complete account registry
replay. Do not reuse its ETS cache as a durable provisioning queue.

## Verification

features/*.feature use only existing DamageBDD HTTP steps. They describe proposed
new endpoints and need a disposable seeded integration environment. They have not
been executed. Provide isolated fixture tokens, conversations and active/suspended
accounts as documented in features/README.md. Never run these tests with production
secrets in a report directory: the supplied runner uploads run artifacts to IPFS.

Required integration tests beyond those HTTP contracts:

- Sophia caller/role checks, reserved names, collisions, stale revisions and tombstones.
- No ejabberd effect before canonical confirmation; duplicate/out-of-order/reorg events.
- Crash immediately before/after registration; unknown outcome; no account takeover.
- Restarted queue, partitioned writers, stale-job fencing, backoff and dead-letter recovery.
- Real native XMPP login, WSS login, bot reply, token revocation and session kick.
- Partial chain history never interpreted as absent/revoked; explicit freshness failure.
- Independent operator ban is preserved; suspension is not unregister.
- Cross-account corpus/history/citation isolation and forged principal fields rejected.
- Prompt injection cannot execute a feature, change identity or increase a budget.
- Model timeout/remote-consent refusal; no fabricated source or silent provider fallback.
- Browser logout/account switch, keyboard handling, XSS, reconnect dedupe and secret logs.

Record installed ejabberd/API version, registry network/contract/ABI, source revision,
confirmation/freshness policy and verified scenario results in release evidence.

## Primary references consulted

- ejabberd API reference: https://docs.ejabberd.im/developer/ejabberd-api/admin-api/
- API permission semantics: https://docs.ejabberd.im/developer/ejabberd-api/permissions/
- OAuth and sasl_auth: https://docs.ejabberd.im/developer/ejabberd-api/oauth/
- XMPP WebSocket listener: https://docs.ejabberd.im/admin/configuration/listen/
- ECAI workspace: https://ecai.damagebdd.com/
- Supplied damage_http.erl, damage_ae.erl, damage_gun.erl, damage_nwc_http.erl,
  damage_node_registry.erl, damage_nwc_ledger_events.erl, steps_http.erl and damage.erl.
