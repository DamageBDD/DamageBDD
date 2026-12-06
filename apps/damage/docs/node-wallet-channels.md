# Unified node wallet and channel administration

## Provenance and deployment boundary

This follow-up patch was generated against the available November 13, 2026
`latest-damage.tar.gz` source archive with the previously supplied
`damage-node-wallet.patch` applied. The recovered best-peers handler calls
`jsx:encode(Body)` on line 287, matching the reported crash location.
It is not a checkout of the live December 6 deployment. Use `git apply --check`
and review differences; do not force-apply or overwrite newer modules blindly.

No live node, private key, wallet operation or fund movement was exercised.
Erlang/OTP and rebar3 were unavailable in the build environment. BEAM compilation,
EUnit and live integration verification must be run in your normal checkout.

## Root cause and boundary contract

`cln:find_best_peer_to_open/1` returns ranked four-tuples:
`{NodeId, Alias, Score, AdvertisedCapacityMsat}`. The old REST handler embedded
those tuples directly in JSON. They are not valid JSX JSON values.

`damage_node_wallet_channel` converts and validates those records at the HTTP
boundary, without changing the CLN ranking API. Maps have `node_id`, `alias`,
`score` and `network_capacity_msat`; the capacity is a decimal string to preserve
large integer precision. Advertised network capacity is NOT verified incoming
liquidity, peer acceptance, reliability or a fee quote.

`GET /api/node_admin/best_peers?amount_sats=10000` uses whole sats. The legacy
`amount_msat` query remains accepted if exactly divisible by 1000. Supplying both
units, duplicates, non-integers or unsupported values returns 400. Unavailable
CLN discovery returns 503; malformed records return 502. Neither becomes a
successful empty list. A genuine empty result remains a successful empty list.

## Wallet layout and balance meaning

The sidebar has one Node wallet destination. Nested modes are Overview,
Channels, Receive, Send, Activity and Inspect. The former `#node-channels-tab`
bookmark redirects to Node wallet's Channels mode. Admin-only rendering and
HTTP authorization remain in place. CLN admin's separate operational tools remain.

The Overview allocation separates confirmed available on-chain funds, held
on-chain funds, and locally owned channel balances. Remote channel capacity is
never added to owned funds. A complete allocation is withheld when source data
is missing or a channel is opening/closing, avoiding an apparently reconciled
aggregate during funding transitions. No fabricated performance history is drawn.

Each channel shows capacity, local ownership percentage, connected/state badge,
currently usable sendable/receivable estimates and expandable raw identifiers.
The percentage uses `to_us_msat / total_msat`, not spendable / total. Offline or
non-normal channels retain accounting balances but are not currently usable.
Healthy empty channel observations yield zero; missing/malformed observations
remain unknown. Spent outputs are excluded from funds. Integer arithmetic avoids
silently rounding large raw msat values in the new views.

## Channel opening and intentional API compatibility changes

The UI supports one reviewed opening at a time:

1. Enter an amount in sats and a peer URI, or discover a peer for that amount.
2. Connect the peer. This action does not fund a channel.
3. Set a wallet holdback, fee allowance, fee policy and announced/unannounced mode.
4. Review the fresh server-side estimate and explicitly confirm funding.
5. Inspect the transaction and channel state until the channel becomes usable.

New authenticated POST endpoints:
- `/api/node_admin/wallet/channel/connect`
- `/api/node_admin/wallet/channel/preview`
- `/api/node_admin/wallet/channel/open`

The preview does not reserve UTXOs or call fundchannel. Funding re-reads CLN,
checks availability/sync state, rejects an already-reported channel to the peer,
checks the planning budget and submits fundchannel once. Funding inputs use whole
sats; this UI supports 546 through 16,777,215 sats, not negotiated large channels.
The lower bound is a syntactic bound, not a promise of practical acceptance.

IMPORTANT: The old `/api/node_admin/open_channel` endpoint now uses the same
reviewed input contract (holdback_sats, fee_allowance_sats, confirmed=true and
idempotency_key are required). The old `/api/node_admin/open_best_channels`
endpoint now returns 409/channel_review_required, without opening channels.
Peer discovery is retained, but the dashboard no longer bulk-funds peers or
silently increases the amount to a peer minimum. Internal CLN automation APIs
are not removed. Update any external clients that rely on these old HTTP writes.

The new `wallet_fundchannel/3` wrapper deliberately does not reuse
`open_channel/3`: that existing third argument is a timeout, not an options map.

### Estimates and uncertainty

The default holdback of 25,000 sats and fee allowance of 1,000 sats are editable
planning assumptions, not an observation of the node's actual configuration or
a fee quote. The allowance is NOT a hard fee cap. The holdback is NOT CLN's
negotiated per-channel `reserve` argument. CLN remains responsible for actual
UTXO selection, fee calculation, emergency reserves and peer negotiation.
The UI does not force zero-confirmation inputs or disable emergency reserves.

The server serializes this dashboard's channel openings on one BEAM node. It
cannot serialize unrelated lightning-cli, plugin or withdrawal activity. Its
budget is an observation, not a transactional reservation or guaranteed remainder.

A successful funding RPC requires a valid txid and is reported as pending
confirmations, never immediately active. Transport errors, generic errors,
broadcast failures or unrecognized successful replies are treated as uncertain.
Only explicit pre-submission rejection codes are treated as a safe failure.
There are no automatic POST retries and no peer-minimum escalation.

Operation keys are bound to actor and normalized inputs. Repeated identical keys
reuse the stored outcome; different inputs conflict. This reuses the existing
wallet ETS operation store (approximately 24 hours, process/application lifetime),
NOT a durable distributed exactly-once journal. Browser session storage remembers
pending intents as an additional UI safeguard, not as authorization or authoritative
node state. It can be unavailable or cleared. After a restart or an unknown result,
inspect listpeerchannels, listfunds and listtransactions before any new request.
A fresh operation key is not a safe remedy for an uncertain broadcast.

## Small-channel diagnosis for the supplied screenshot

The screenshot reports 39,969 sats confirmed available. Its 50,000-sat automation
reserve already exceeds that balance by 10,031 sats, before any channel or fee.
The 200,000-sat target and 100,000-sat minimum are independently unaffordable.

Under an illustrative 25,000-sat holdback and 1,000-sat fee allowance:
39,969 - 25,000 - 1,000 = 13,969 sats of estimated channel budget.
This is not a funding quote. CLN's documented default emergency reserve is
25,000 sats for anchor channels, and its default effective-capacity threshold is
10,000 sats. Effective capacity is not identical to the funding amount. Peer
policies, reserves and commitment/funding costs can still reject a small opening.
Do not disable safety reserves merely to fit a channel into this balance.

Read-only checks on the actual node:

```sh
lightning-cli getinfo
lightning-cli listfunds
lightning-cli listpeerchannels
lightning-cli listconfigs min-emergency-msat
lightning-cli listconfigs min-capacity-sat
lightning-cli feerates perkw
```

Choose a peer that accepts the reviewed size. A self-funded channel primarily
provides outgoing capacity; it does not automatically provide incoming capacity.
`announce=false` changes publication, not the peer's acceptance requirements.
Do not use `push_msat` to manufacture inbound liquidity: it gifts funds to the peer.

Official references checked December 6, 2026:
- https://github.com/talentdeficit/jsx (JSON term representation)
- https://docs.corelightning.org/reference/fundchannel
- https://docs.corelightning.org/reference/listpeerchannels
- https://docs.corelightning.org/reference/listfunds
- https://docs.corelightning.org/reference/lightningd-config

## Apply and verify

From the repository root, with existing changes backed up:

```sh
PATCH="$HOME/Downloads/damagebdd-wallet-channels.patch"
git apply --check "$PATCH"
git apply "$PATCH"
rebar3 compile
rebar3 eunit --module=damage_node_wallet_channel_tests

node --test \
  apps/damage/test/scripts/node_wallet_channels.test.mjs \
  apps/damage/test/scripts/node_wallet_dashboard.test.mjs \
  apps/damage/test/scripts/dashboard_navigation.test.mjs

python3 apps/damage/test/scripts/test_node_admin_navigation.py
python3 apps/damage/test/scripts/test_tax_dashboard_navigation.py
python3 apps/damage/test/scripts/node_wallet_browser_test.py --out /tmp/node-wallet-existing
python3 apps/damage/test/scripts/node_wallet_channels_browser_test.py --out /tmp/node-wallet-channels
python3 apps/damage/test/scripts/dashboard_navigation_browser_test.py --out /tmp/dashboard-navigation
```

Browser tests require Python Playwright and a Chromium executable; pass
`--chromium /path/to/chromium` when needed. All API responses in these tests are
fixtures. The new channel browser test supplies storage/UUID shims because the
build environment blocks browser navigation; restoration of a saved operation
is tested on reinitialization, not against a real-origin storage persistence policy.

The bundle's preview is a self-contained fixture built from the production
markup/CSS/JS. It does not connect to a node. Use its sidebar to open Node wallet.
The populated channel screenshot contains explicitly labelled example channels,
not a claim about the actual node's channels.

After successful compile and tests, use the normal release/restart process so
both Erlang modules and dashboard assets are updated. Then hard-refresh the
browser. Do not hot-load only the HTTP module while leaving its new helper absent.
Check source health independently: the JSX fix does not grant missing CLN rune
permissions or repair an unavailable CLN method.

The nearby AE connection-closed warning and legacy identity-ciphertext warnings
are separate observations. This patch does not migrate identity ciphertext or
change the AE connection pool.
