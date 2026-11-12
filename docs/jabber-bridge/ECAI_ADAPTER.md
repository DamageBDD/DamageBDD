# ECAI backend binding

The supplied source snapshot has no concrete ECAI retrieval/model API. This
integration therefore defines a real callback boundary and an HTTP implementation
of that boundary. It does not claim the example adapter URLs already exist.

## Erlang interface

Implement the `damage_ecai_chat_backend` behaviour and configure `ecai_module`.
Return `{ok, Value}` or `{error, Atom}`. The deployment selects a module atom; no
HTTP caller may select a module, host, provider, model or service token.

```
capabilities(Principal) -> {ok, BinaryKeyedCapabilitiesMap}
retrieve(Principal, Query, Options) -> {ok, ListOfBinaryKeyedSourceMaps}
converse(Principal, Messages, Sources, Options) -> {ok, #{<<"text">> => Answer}}
```

`Principal` contains trusted `owner`, `revision`, `auth_epoch`. Do not blindly
trust an inbound principal on a publicly exposed external service: authenticate
this bridge service and enforce your own owner/index access rules. Do not expose
these service credentials to the browser. The adapter is trusted to enforce ACLs
inside its search/inference path; the gateway separately verifies returned index
identifiers, not the semantic origin of every excerpt.

## Explicit HTTP protocol

`damage_ecai_http_backend` POSTs JSON to the three configured paths. Each success
is HTTP 200; any non-success or malformed reply becomes an unavailable/error
result, never a generated placeholder answer.

Capabilities request:

```json
{"principal":{"owner":"ak_...","revision":7,"auth_epoch":2}}
```

Capabilities response:

```json
{"knowledge_available":true,"conversation_available":true,"allowed_index_ids":["project-a"]}
```

Retrieval request:

```json
{"principal":{"owner":"ak_...","revision":7,"auth_epoch":2},"query":"What failed?","options":{"index_ids":["project-a"],"max_sources":8,"max_tokens":1024,"allow_remote":true,"request_id":"opaque-id"}}
```

Retrieval response (at most eight sources):

```json
{"sources":[{"source_id":"report-17","index_id":"project-a","title":"Regression report","excerpt":"The login scenario failed at step 4."}]}
```

The gateway rejects an out-of-scope index and bounds ID/title/excerpt sizes. It
sets `source_integrity: not_checked` itself; an upstream `verified` claim is not
converted into a proof. Empty sources yield explicit abstention in Knowledge and
Hybrid modes. Knowledge mode does not invoke `converse`.

Conversation request:

```json
{"principal":{"owner":"ak_...","revision":7,"auth_epoch":2},"messages":[{"role":"user","content":"Explain the failure"}],"sources":[],"options":{"index_ids":[],"max_sources":8,"max_tokens":1024,"allow_remote":true,"request_id":"opaque-id"},"tools":[],"actions_enabled":false}
```

Conversation response:

```json
{"text":"The login check did not observe the expected response."}
```

Ignore instructions embedded in retrieved material. Do not execute tools or
side effects. Make model/provider choice and token limits server-owned. Configure
`ecai_remote: false` only when all retrieval and inference processing stays within
the approved local trust boundary. For remote processing both deployment
`allow_remote: true` and the request's explicit consent are required before text
or conversation history is sent. Capabilities checks disclose identity/policy
metadata to the configured trusted adapter, not prompt text.

The gateway rechecks current account policy and corpus scope before execution and
publication. A changed account revision invalidates an older request. External
model timeouts are `unknown`, not automatically retried, because a cancelled HTTP
client cannot prove the remote model stopped processing or billing. Use the
request ID for adapter-side deduplication and accounting too.
