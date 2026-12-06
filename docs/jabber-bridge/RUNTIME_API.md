# Runtime API, version 1

This describes the source in this bundle. `design/openapi.yaml` is the original
proposal and is not the authoritative runtime schema. The executable HTTP handler
is `damage_jabber_http.erl`; `openapi-runtime.yaml` summarises its routes.

All API calls use the existing validated DamageBDD bearer token or same-origin
cookie. URL access tokens and Nostr headers are not accepted on these new paths.
Cookie writes require the exact configured `Origin` and `X-Damage-CSRF: 1`.
Bearer CLI calls may omit Origin; a supplied browser Origin must still match.
Responses are no-store. `X-Damage-Account` pins the browser's current owner; the
server compares it with authentication, never treats it as authority.

POST JSON has a 73,728-byte cumulative limit. Unknown body fields are rejected.
`Idempotency-Key` is 8–128 bytes where required; it is scoped to owner and operation.
The same key/payload returns the durable object; conflicting payloads return 409.

| Method/path | JSON/body or binding | Success |
|---|---|---|
| POST /api/jabber/registrations | localpart; idempotency key | 200 intent |
| POST /api/jabber/transactions | intent_id, signed_tx | 202 submission state |
| GET /api/jabber/account | authenticated owner | 200 desired + observed state |
| POST /api/jabber/account/intents | action, expected_revision; idempotency key | 200 intent |
| POST /api/jabber/account/sync | {} | 202 pending |
| GET /api/jabber/operations/{operation_id} | owned intent ID | 200 intent state |
| POST /api/jabber/sessions | {}; idempotency key | 201 X-OAUTH2 credential |
| DELETE /api/jabber/sessions/{session_id} | owned session ID | 200 revoked and disconnected |
| GET /api/chat/capabilities | authenticated owner | 200 available modes/indexes |
| POST /api/chat/conversations | mode, index_ids, optional title; idempotency key | 201 conversation |
| GET /api/chat/conversations/{conversation_id} | owned conversation ID | 200 metadata, not transcript |
| POST /api/chat/conversations/{conversation_id}/messages | text, allow_remote; idempotency key | 202 request |
| GET /api/chat/requests/{request_id} | owned request ID | 200 status/result |
| GET /api/chat/requests/{request_id}/events | owned request ID | 200 finite SSE |

Lifecycle actions are suspend, resume, revoke, rotate_credentials. Contract calls
also contain a server-prepared deadline enforced in Sophia. Neither owner nor
registry/provider/domain selection is accepted in user JSON. Expected revisions
prevent stale mutations. The wallet signs and returns, rather than broadcasting.

SSE emits durable `request` state events and heartbeat comments, not token-level
model streaming. It ends on a terminal state or after 60 seconds. Reconnect/read
reauthorises the request. There is no replay cursor beyond the current durable
state; clients must not infer exact-once event delivery.

Knowledge/Chat/Hybrid names on the wire are lowercase. `index_ids` is a subset of
the authorised backend indexes. Missing/empty indexes in Knowledge/Hybrid result
in abstention; no implicit search of every corpus. `project_id`, provider URLs,
model names and tool calls are not supported request fields. `allow_remote` is a
boolean and must be true when the configured remote adapter will receive text.

Session credentials contain session_id, jid, token, expires_at (Unix seconds),
websocket_url and mechanism. They are only returned after a fresh authorised
account has observed readiness and no ban. Repeated issuance with the same key
returns the same live credential; an expired/revoked record does not mint another.
Revocation disconnects all current resources of the JID, not just one browser tab.

Errors are `{ "error": { "code": "UPPERCASE_CODE" } }`. Ownership mismatches
return 404, not the other account's details. Authentication failure is 401;
forbidden input fields are 400; CSRF/policy/corpus denial is 403; idempotency or
state conflicts are 409; rate limits are 429; unavailable/stale services are 503.
Preparation failures also remain explicit in a 200 intent with `status: failed`.
A submission timeout is `broadcast_unknown`; do not replace that with ready.

Capabilities can be empty when no usable backend or fresh grant exists. This is
not a simulated ECAI answer. Source citations are excerpts with index_id,
source_id, title, excerpt and source_integrity, not automatically browsable URLs.
