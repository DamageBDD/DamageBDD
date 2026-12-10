# Account compute connectors and DAMAGE admission metering

ECAI account inference now defaults to the node's existing shared provider pool.
Each new admitted request pays a fixed DAMAGE tariff before inference. Accounts
can instead select their own OpenAI, Anthropic or approved Ollama connector.
An account connector uses only that account's credential and does not incur the
node DAMAGE tariff; the external provider's own charges still apply.

## Review findings addressed

| Previous behavior | Change |
| --- | --- |
| AI provider settings and runtime selection were node-wide | Separate account registry, selected connector and explicit node/account route |
| Existing AWS/GCP settings were account-scoped but only reserved cloud capacity | Preserve that workflow and distinguish it from live inference connectors |
| Dashboard chat could call local Ollama directly | Authenticated external inference passes through the account compute boundary |
| Provider receipt protection did not debit user DAMAGE | Confirm an actual token `spend` before dispatch |
| Legacy chat accepted client-selected user IDs | Derive payer and retrieval principal from authenticated server state |
| Provider receipts were keyed only by content and target | Include account/request scope for metered requests |

The boundary covers dashboard conversations, `/ecai/chat`, `/api/chat`,
`/api/generate`, the ECAI chat-completions action and the WebSocket chat handler.
Trusted node maintenance callers retain their existing internal pool APIs.
This change does not meter every Erlang function, index job, public browser
demonstration or DamageBDD BDD execution. Those retain their separate policies.

## Account settings

Open **Settings → Compute**. The default provider starts as **Shared node
compute**. Choose **Add provider**, choose the provider and enter its API key,
then choose **Fetch models**. Select an exact ID from the returned list and
choose **Save & use provider**. No model ID is required to fetch the list.
The saved provider appears in the same default-provider selector as shared
node compute. Provider cards show the saved-key status and offer **Edit** and
**Test connection**. Advanced endpoint and output-limit settings stay collapsed
until needed.

Editing an existing provider fetches its current model list using the saved
credential. **Refresh models** fetches it again. Provider, endpoint or key
changes invalidate the previous list. If a saved model is missing from the
fresh response, the UI asks you to select a listed model; it never silently
replaces the model or switches to node compute. IDs are used verbatim, including
their suffixes. Direct Ollama cloud names can differ from the aliases used by a
local Ollama instance. Saving provider edits requires a selection from the
current successful fetch. A nondefault provider can still be removed without
choosing a new model after the fetch completes or fails.

**API key saved** confirms that a credential reference was saved for this
account. It does not claim the key is valid, readable while the vault is locked,
or authorized for the chosen model. **Test connection** checks the saved
credential against the provider's model catalog. It reports whether the selected
model is listed, without generating text or charging DAMAGE. Some catalogs,
including Ollama's public cloud catalog, are readable without valid inference
credentials. A successful catalog request proves reachability and discovery,
not API-key validity or that a future generation request will succeed. Save
edits before using **Test connection**. **Fetch models** can use an unsaved key
transiently; it neither saves the connector nor changes the selected route.

`GET /ecai/compute/connectors` returns `{ok: true, data: ...}` containing:

```json
{
  "revision": 0,
  "mode": "node",
  "selected_connector": "",
  "connectors": [],
  "billing": {
    "currency": "DAMAGE",
    "decimals": 8,
    "price_units": 100000000,
    "unit": "inference_request"
  }
}
```

`POST` to the same path requires an explicit managed-account bearer token and
the current revision. Send only `revision`, `mode`, `selected_connector` and
`connectors`; never echo the `billing` object. A connector has `id`, `provider`,
`model`, `enabled` and optional `api_key`, `host`, `port`, `transport` and
`max_output_tokens`. The API never accepts an owner, arbitrary vault reference,
server environment variable, provider module, HTTP headers or TLS overrides.

Keys are write-only, encrypted in the existing secrets vault under
`{agent, Owner, <<"compute">>}` and excluded from settings responses. Blank keys
preserve an existing credential only for the same connector destination. Changing
the destination requires a new key. Removing a connector removes its routing
reference; old immutable vault entries are not automatically garbage-collected.
The service rejects stale edits and never overwrites node provider settings.

Fresh model discovery endpoint (also usable before saving a new connector):

```http
POST /ecai/compute/connectors/models
Authorization: Bearer ACCOUNT_TOKEN
Content-Type: application/json

{"revision": 1, "connector": {"id": "provider-1", "provider": "ollama", "host": "ollama.com", "port": 443, "transport": "tls"}}
```

The exact connector fields are `id`, `provider`, `host`, `port`, `transport`,
and optional write-only `api_key`. A missing or blank key reuses the account's
saved credential only when the connector ID and destination match. New
authenticated providers need an explicit key. Supplied keys are used only for
this request and are not written to settings or the vault. The response contains
the connector ID, revision, exact model IDs, elapsed time and
`generation_tested: false`; it never returns keys or raw provider errors.

Each discovery action requests the provider's current catalog: Ollama
`/api/tags`, OpenAI `/v1/models`, or Anthropic `/v1/models` with bounded cursor
pagination. There is no bundled model list or persisted catalog cache. Invalid
or incomplete responses fail rather than appearing as a complete list. Discovery
shares the connection-test concurrency, deadline, endpoint policy and account
revision guards. The browser discards stale responses after account or form
changes. Keys stay only in the password field until saving, cancelling or
changing account; they are never stored in browser persistent storage.

Connection test endpoint:

```http
POST /ecai/compute/connectors/CONNECTOR_ID/test
Authorization: Bearer ACCOUNT_TOKEN
Content-Type: application/json

{"revision": 1}
```

Only `revision` is accepted in the body. The authenticated account supplies
ownership; the selected connector ID comes from the path. The server uses the
saved destination and vault credential, enforces current endpoint policy,
limits concurrency and request duration, and rejects a result if the saved
revision changes during the test. Responses expose model IDs and status, never
provider credentials or raw provider error bodies. A provider rejecting its API
key is distinct from an expired ECAI login.

Account model discovery exposes the selected model plus `ecai/chat:latest` and
`ecai/code:latest`. A failed, disabled or unavailable account connector fails
closed; it never switches to paid node compute. Anonymous generation is now
rejected, including when the legacy Ollama API authentication toggle is disabled.
Public health/catalog reads and deterministic browser demos remain available.

## Operator configuration

Add or override these entries in the existing `ecai` application configuration:

```erlang
{compute_settings_enabled, true},
{compute_damage_price_units, 100000000}, % 1 DAMAGE per admitted request
{compute_max_output_tokens, 4096},
{compute_request_timeout_ms, 300000},
{account_compute_max_inflight, 4},
{account_compute_ollama_endpoints, []}.
```

The default 1 DAMAGE tariff is an explicit implementation default, not a market
price or a measured GPU/token conversion. Prices are positive integer token base
units with 8 decimals. Restart the compute meter after changing its tariff.
Output limits are enforced separately from billing; requests are not priced by
actual input/output token count or CPU time.

Account endpoints default to the fixed HTTPS provider hosts. Additional Ollama
destinations require an explicit operator declaration, for example:

```erlang
{account_compute_ollama_endpoints, [
    #{host => <<"ollama.customer.example">>, port => 443,
      transport => tls, requires_key => true}
]}.
```

No local node endpoint, environment credential or node vault reference is
implicitly delegated to an account. Existing node-wide settings still control
the shared pool. Enabling an extra account endpoint delegates access to that
destination to account holders, so configure only intended inference services.

The default payment adapter requires the existing DamageBDD APIs
`damage_ae:contract_call_payfor_user_safe/5`, `identity_server:get_account/1`,
the node signing key and a usable DAMAGE balance snapshot. It signs as the
authenticated custodial account and spends to the node account. The node pays
the AE transaction fee through the existing PayingFor wrapper. An account equal
to the node signer is rejected by that wrapper; trusted operator maintenance
continues through the internal node APIs. Noncustodial wallet signing is not
implemented by this adapter. Missing/unlocked-key or payment infrastructure
failures block node inference; they never produce a fabricated balance or debit.

## Admission, retries and failure handling

1. Validate the authenticated route and bounded output settings.
2. Persist a receipt keyed by account and `Idempotency-Key` before attempting payment.
3. Confirm a successful mined spend for the expected account and token contract.
4. Persist payment evidence before dispatching one logical inference attempt.
5. Persist the result for retries with the same key and request fingerprint.

Supply a stable `Idempotency-Key` (1–128 bytes) when retrying a node request.
Reusing it with a changed request returns a conflict. Without a key, each call
is a new billable request. Account connectors currently rely on their provider's
own request behavior; the node payment ledger does not deduplicate BYO requests.
The receipt ledger belongs to this node; the token contract does not enforce a
network-wide idempotency key. Dashboard conversation retries may rebuild a
different prompt after history or retrieved evidence changes. Such retries
return a conflict rather than replaying the older response or charging twice.

**Admission is charged before execution.** A later model error, queue race or
client disconnect does not automatically refund that spend. The default limits
allow one outstanding node admission per account. Separate accounts can proceed
concurrently. A failed chain preflight or confirmed revert does not dispatch
compute. An uncertain payment or dispatch blocks further node admissions for
that account until operator review. No automatic resubmission occurs.

The meter stores completed model responses in its private, mode-0600 DETS file
to replay results. It does not persist prompts, provider keys or raw provider
error bodies. Retention/compaction and automatic refunds are not included.

Trusted Erlang operator inspection:

```erlang
ecai_compute_meter:receipt(Owner, IdempotencyKey).
```

After investigating the saved transaction evidence and possible inference,
the operator may explicitly close an uncertain receipt:

```erlang
ecai_compute_meter:close_uncertain(Owner, IdempotencyKey,
    <<"Reviewed transaction and provider logs; closed without retry or refund">>).
```

This records the note and time, preserves evidence, unblocks new requests and
permanently prevents reuse of the old key. It performs no transfer, refund or
retry and does not assert that an uncertain payment succeeded. This operator
function is deliberately not exposed as an account HTTP mutation.

## Validation scope

The supplied source was compiled with a local OTP 27 runtime. Focused EUnit and
fixture tests exercise account isolation, write-only credentials, endpoint
validation, routing, payer propagation, bounded inference, replay, concurrent
admission, restarts, uncertain payment handling and receipt validation. Browser
controller tests exercise account switching, settings edits and key clearing.
Existing cloud reservation and provider configuration tests were also run.

For the fresh model discovery update, 94 core EUnit cases, 13 connection-test
and discovery HTTP cases, 11 existing compute HTTP cases and 15 provider-catalog
transport cases passed: 133 unique EUnit cases in total. The dashboard controller
and provider onboarding checks also passed, along with 15 Python
contract/isolation checks. Coverage includes transient credentials, saved-key
scope, endpoint revocation, exact model IDs, pagination, removed models and stale
browser responses. The earlier compute-only suite's duplicate `efTitle` HTML ID
is a known baseline issue. Interactive browser validation was not performed;
the previous attempt was blocked by local process/socket restrictions and the
remote browser cannot open local preview files.

The upload contains the ECAI app rather than the entire umbrella repository.
Full release compilation, a live provider request, a live token transfer and
deployment were not performed. The adapter was reviewed against the supplied
project's saved DamageBDD source and its staged-payment API; run the normal
umbrella build and an operator-controlled integration check before deployment.
