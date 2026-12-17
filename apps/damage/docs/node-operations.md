# Node operations

Use **Node administration → Operations** or an authenticated GET to
`/api/node_admin/operations`. An admin can refresh the snapshot and download
the same observations as JSON. The UI fetches on opening and on refresh.
A snapshot includes UTC milliseconds, the build revision, relay states,
wallet configuration, counters, refresh history and configured public IDs.
The endpoint does not generate an invoice, probe a wallet, query the exchange,
perform a registry simulation or submit transactions.

## Build and test

Run from the umbrella checkout in an isolated test environment.

```sh
rebar3 compile &&
rebar3 eunit --module=damage_nwc_relay_health_tests,damage_operations_tests,damage_operations_metrics_tests,damage_nwc_l402_new_tests,damage_nwc_readonly_tests,damage_metrics_tests,damage_l402_execution_quote_tests
```

For the offline UI test use Python Playwright and Chromium. Set
`--chromium /path/to/chromium` if needed.

```sh
python3 -B apps/damage/test/scripts/node_operations_browser_test.py
```

## Site settings

Keep the existing wallet mode, pinned keys, acceptance setting, legacy ledgers
and payment restrictions. This change does not accept or provision wallets.
Add only relays approved for the deployment. Review their availability,
privacy and policies first. Replies are encrypted and sent to subscribed
relays. Relay operators can observe event metadata. New server configuration
does not rewrite connection strings already installed on client devices.

A sample site entry for testing three distinct relays with a minimum of two follows.
Merge into the existing damage application list and preserve site-specific profiles.

```erlang
{nwc_min_connected_relays, 2},
{nwc_relays, [
    #{url => <<"wss://nos.lol">>},
    #{url => <<"wss://relay.primal.net">>, profile => primal},
    #{url => <<"wss://relay.damus.io">>, profile => cloudflare_browser}
]}
```

The fixed allowlist remains in `damage_nwc_relay_policy`. The listener does
not silently add a fallback for an empty explicit list. The L402 mint check
requires the configured minimum on the actual URI relay set. A request that
restricts its URI to a single relay will be blocked under this policy.
If a relay fails after a challenge, recheck the original order and payment
before taking further action. Readiness does not guarantee future service.

The optional `nwc_operations_references` application setting accepts a map
with `registration_tx`, `deployment_tx` and `binding_tx` as public
transaction hashes. The node reads account and contract IDs from its
configuration. Identifier checks cover type and encoding. Verify ownership,
transaction outcomes and relationships separately against the chain.
Update or remove the references on any deployment change.

Deploy the complete release in a maintenance window. The listener now uses
per-connection workers and confirmed subscriptions. Avoid loading a single
beam into a running listener. Before any restart check unsettled payments,
live proofs, pending top-ups, active work and scheduled checks pinned to an
earlier revision. Export evidence first. Use the previous complete release
and its matching site configuration for rollback.

## Collecting evidence

Use a normal node-admin session. No token in the URL, command history or
evidence. Non-admin and L402 requests are refused with 403. Only GET is
allowed. Treat the JSON as operational data and review before sharing.

```sh
(
  set -eu
  umask 077
  file=$(mktemp ./node-operations.XXXXXXXX)
  printf 'Authorization: Bearer %s\n' "${AUTH_TOKEN:?set a node admin token}" |
    curl -fsS -H @- -H 'Accept: application/json' "${NODE_URL:?set the HTTPS node origin}/api/node_admin/operations" -o "$file"
  python3 -m json.tool "$file" >/dev/null
  sha256sum "$file"
)
```

* The sampler holds at most 288 snapshots at about five-minute intervals.
  It starts after ten seconds. API reads do not insert history. Samples
  contain relay states and reply counts, price timestamp and aggregate counters.
  A sampler restart resets history and changes the instance ID. Keep off-node
  exports to compare longer intervals or detect a node outage.
* Compare counters over the same instance and revision. Wait for requests to
  finish. The global challenge counter covers all routes. Compare each
  `damage_l402_challenges_by_route_total` with the matching completed HTTP 402
  series. Unclassified paths use `other`. Snapshot reads also count as HTTP
  requests in that group. Requests in progress, unrelated traffic, resets
  or missing samples can prevent reconciliation. Do not infer a payment
  from an HTTP 200. Check settlements and redemptions separately. These
  aggregates cannot attribute an individual request to a particular client.
* The price feed records its last 16 attempts in memory, with start and finish
  times and outcomes. It schedules the next attempt ten minutes after completion.
  A failed fetch may leave a usable earlier price. The execution quote age limit
  is twenty minutes. Compare quote creation times with the feed timestamp.
  A feed restart clears its records.
* A confirmed subscription requires EOSE or a verified addressed request
  for the current connection and subscription. A CLOSED frame or confirmation
  timeout removes that path and schedules recovery. Disabled relays require review.
  An open socket alone does not demonstrate receipt.
* Reply counts refer to copies of signed NIP-47 responses sent on each current
  connection, including error responses. Local send failures are separate.
  The queued count is the sum of accepted, rejected, pending and unconfirmed.
  An OK frame counts once for the matching response on that socket and stream.
  There are at most 64 pending IDs per connection. After 30 seconds or on
  overflow the observation is unconfirmed. The tracker never resends.
  Counts reset on reconnection. History can miss brief outages between samples.
  Relay acceptance does not prove delivery
  to the client. Capture before and after snapshots around each external test.
* Wallet gate and spending fields describe configuration and advertised methods.
  Keep delivery unverified until a separate client has verified signed replies
  to get_info and get_balance with the expected signer and balance. Test each
  relay advertised by the relevant URI. Test older wallets separately. Do not
  share a wallet URI, token, preimage or private key.

## Staging acceptance

1. Confirm all three distinct subscriptions and the two-relay minimum.
2. In an isolated test environment close one path and observe healthy 2/3.
   Close a second and observe degraded 1/3. Check the L402 mint gate refuses
   deficient service without issuing a challenge. Never pay as part of this check.
3. Restore both paths. Confirm recovery without restarting the surviving socket.
   Inspect per-connection replies during independent client checks and retain failures.
4. Observe two price attempts and compare counters around controlled requests.
   If acceptance is staged, expect a blocked mint. Check the signed client path
   separately from registration simulation. Never label a blocked mint as usable.
5. Recheck the first scheduled result after the release. Keep an independent
   monitor outside the node to detect missed runs or loss of the node itself.
