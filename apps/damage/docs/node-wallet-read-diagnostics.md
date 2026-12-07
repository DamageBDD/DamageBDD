# Wallet read diagnostics and peer discovery

This follow-up applies after damagebdd-wallet-channels.patch. It is a code change,
not a credential rotation: deploying it does not grant the read rune new rights.

## Confirmed incident

The supplied snapshot at 2026-12-06T10:31:32Z reports successful getinfo, listfunds
and listpeerchannels observations, with 39,969 confirmed unreserved sats and a
successful empty channel list. Only feerates failed: CLN code 1502, method excluded
by the list/get/summary read-rune restriction. The generic degraded notice hid
that useful distinction. Zero channels did not cause the degraded classification.
The warnings array held node sync warnings, not source-health errors.

Peer discovery had a separate client-side issue: it was disabled until a funding
amount was entered. Its older backend path also used cln_rune rather than
cln_readonly_rune, consulted a cache that collapsed failed graph reads to an empty
list, and resolved aliases over all scored candidates before selecting the top
five. The user's summary is not the discovery endpoint response; it cannot prove
which backend failure occurred in that live request. Zero currently connected
peers does not prove that persisted gossip is empty.

## Changes

- Summary now includes health_issues: failed method, permission/RPC/transport kind,
  numeric RPC code when available, impact, and corrective action. wallet_state is
  still degraded while a required read fails. No success or zero is fabricated.
- The notice distinguishes a fee-only denial from balance-source failure. Inspect
  renders structured nested error messages, not [object Object], and shows remedies.
- Discover peers works with no peer or amount. If supplied, the amount must still
  be a positive bounded integer. No default funding amount is silently selected.
- /api/node_admin/best_peers uses discover_wallet_peers/1, a dedicated read-only
  path, without the legacy cache or spending pool workers. The legacy tuple APIs
  and channel-funding code are unchanged.
- Discovery makes one getinfo, one listchannels and at most one listnodes call.
  The configured cln_readonly_rune is the only credential it reads; there is no
  privileged-rune fallback. The three-method allowlist is enforced in the adapter.
- HTTP reads share a 20-second remaining-deadline budget, with connect/read limits,
  no retries and a 64-MiB response ceiling. The browser also has a 25-second GET
  timeout. Graph parsing/ranking CPU time is not a hard real-time guarantee.
- Results distinguish ready, partial, gossip_empty, no_candidates, invalid_graph
  and unavailable. Diagnostics include current peer count, graph direction count,
  active direction count, ignored rows, known nodes and candidate counts.
- Candidates rank by active advertised channel capacity, then channel count. The
  same channel is counted once per endpoint, not twice for opposite directions.
  The node's own ID is excluded. Aliases are optional and HTML-escaped.
- An amount is NOT a claim that a peer accepts a channel of that size. The API
  explicitly returns min_channel_sats=null and acceptance_verified=false.
- Discovery never connects peers, reserves inputs, opens channels or retries a
  spending action. All existing review/confirmation gates remain intact.

## Correct the fee-read permission separately

Use a fresh rune, not a child of the currently restricted read rune. Example
policy matching the existing list/get/summary policy, plus feerates:

```sh
lightning-cli -k createrune \
  restrictions='[["method^list","method^get","method=summary","method=feerates"],["method/listdatastore"]]'
```

This command prints a credential: keep its output private and do not put it in
Git, a browser, logs or chat. Retain any additional deployment-specific expiry,
identity or rate restrictions when issuing the replacement. Do not replace the
spending credential, mint an unrestricted rune, or use the spending rune as a
fallback for reads.

Store the replacement under the existing node-global cln_readonly_rune secret,
sync the store, and reload the CLN backend in a controlled maintenance window.
Workers retain their loaded credentials; changing the stored secret alone does
not refresh an already-running pooled feerates caller. The new discovery path
reads the secret per request.

After reload, damage_cln:feerates() exercises the actual application read path.
A successful local lightning-cli feerates perkw alone does not verify the REST
rune used by DamageBDD. Refresh the wallet and verify sources.feerates.ok=true.

## Diagnose gossip without funding

```sh
lightning-cli getinfo
lightning-cli listpeers
lightning-cli listnodes | jq -e '.nodes | arrays | {known_nodes: length}'
lightning-cli listchannels | jq -e '.channels | arrays | {channel_directions: length}'
```

If channel announcements are genuinely absent, connect a known, verified peer
using its complete nodeid@host:port. Connecting does not fund a channel. Allow
normal gossip synchronization, then retry discovery; this code does not add
hard-coded seed peers or scrape third-party node lists.

An advertised onion address and a loopback bind are not proof of broken Tor or
working outbound connectivity. Inspect proxy and always-use-proxy settings and
the connect RPC's actual error before changing networking.

## Verification commands

```sh
rebar3 compile
rebar3 eunit --module=damage_cln_read_diagnostics_tests
rebar3 eunit --module=damage_node_wallet_channel_tests
node --test apps/damage/test/scripts/node_wallet_read_diagnostics.test.mjs \
  apps/damage/test/scripts/node_wallet_channels.test.mjs \
  apps/damage/test/scripts/node_wallet_dashboard.test.mjs \
  apps/damage/test/scripts/dashboard_navigation.test.mjs
python3 apps/damage/test/scripts/node_wallet_read_diagnostics_browser_test.py \
  --out /tmp/wallet-read-diagnostics --chromium /usr/bin/chromium
```

The browser suites use deterministic mocked HTTP responses and storage shims.
They do not prove live-node permissions, gossip health, Tor reachability, or
funding success. Run the EUnit modules in the real umbrella checkout.

## Primary references

- https://docs.corelightning.org/reference/createrune
- https://docs.corelightning.org/reference/checkrune
- https://docs.corelightning.org/reference/listchannels
- https://docs.corelightning.org/reference/listnodes
- https://docs.corelightning.org/reference/connect
- https://docs.corelightning.org/reference/lightningd-config
