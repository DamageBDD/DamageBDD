# Operate signed agent verification

An agent can use its own Ed25519 key and Aeternity address. The browser proof
or self-signed API token identifies the wallet. A separate signature authorises
one fixed-price DAMAGE payment. The agent keeps the key. The node signs the
outer PayingFor transaction and pays the AE fees.

## Deployment

1. Build and deploy the service with the updated vanillae application. Start
   with sponsorship disabled. Confirm that the operator can read and write
   the private state directory, the node signer is unlocked, the AE node is
   synced and the report store works.
2. Review the allowed step modules, runner isolation, node context, outbound
   network rules, report visibility and AE fee budget before serving agents.
   The execution context includes node defaults and locked values. Keep
   operator credentials out of anything visible to untrusted features.
   Each sponsored transaction can incur fees even if the contract reverts.
3. Set the following option in the existing `damage` application list in
   `sys.config` and restart the node when ready.

   ```erlang
   {wallet_verification_enabled, true}
   ```

4. Route the wallet, quote, execution and receipt requests to the same node.
   Keep POST retries disabled in the proxy. Allow for up to 90 seconds of
   execution response time plus network overhead. If the connection drops,
   the worker can continue. Preserve Authorization headers and redact them
   from logs. The service uses the Cowboy peer for rate limiting. Behind a
   shared proxy that limit applies to the proxy as a whole.
5. Publish the separate DamageBDD.com change with the two Python downloads
   and the [agent guide](https://damagebdd.com/agents). Check the configured
   API origin, the node address and the mainnet DAMAGE contract independently.
   Expose a trusted copy of the node's public address for client pinning.

The flag defaults to false. With the flag off, quotes and new submissions
are disabled. Existing receipts stay readable. Switching the flag off cannot
reverse a broadcast or stop work that is already paid for.

## Acceptance checks

Use a fresh local key and the agent guide. The API accepts an explicit
`Authorization: Bearer` header with an `ae1` token or a wallet-mode `ds1`
session. The normal browser login flow does not sign a spend. The old
`/tx/` route remains closed. Managed execution stays on `/execute_feature/`.

| Request | Expected result |
| --- | --- |
| POST `/ai/bdd/validate` | Free syntax and catalog check. No execution. |
| POST `/accounts/wallet/quote` with an empty wallet | HTTP 402. Verify that the funding address equals the client's local address and check the shortfall. An unreadable balance must give HTTP 503. |
| Same quote with sufficient DAMAGE | HTTP 200 and a five-minute quote with a short-lived unsigned contract call. |
| POST `/accounts/wallet/execute` | A fresh detached signature over the exact sponsored inner transaction is mandatory. One confirmed spend permits one execution. |
| GET `/accounts/wallet/receipt/QUOTE_ID` | The same owner sees the result. Another wallet gets HTTP 404. |

Only enable a funded acceptance run with a reviewed feature, a trusted node
and a spending cap. Confirm the actual transfer, the sponsor fee, the
transaction hash and the published report against the receipt. A local test
with a simulated node cannot verify these mainnet effects.

## Accounting and recovery

The price is the dry-run step cost in atomic units, rounded up. One DAMAGE
is 100000000 units. The service accepts one UTF-8 feature up to 64 KiB at
concurrency 1. It rechecks the price, feature digest, execution context proofs
and catalog and runner revisions before submission. A quote expires after
five minutes and the inner transaction has a ten-block lifetime from
preparation. Either deadline can prevent submission.

The existing contract call uses `spend(node, amount, feature_sha256, quote_id)`.
Because payment precedes execution, the final argument is a quote identifier.
The actual report CID appears in the receipt after publication. Match the
on-chain calldata to the receipt using the quote ID and feature digest.
Consumers expecting an IPFS CID in the fourth argument must handle this case.

Unsigned offers are held in memory and lost on restart. The service syncs
the calculated outer transaction hash to `wallet/verification.dets` under
the configured state directory before broadcast. Keep this file on persistent
local storage and back it up. Receipts exclude the bearer, signature, private
key and raw feature. Monitor disk use as this store has no automatic pruning.

- HTTP 200 with confirmed settlement, success and a report hash indicates a pass.
- HTTP 400 with confirmed settlement and a failed result indicates a paid
  failed test. The entire quoted amount is prepaid. There is no automatic refund.
- For HTTP 202, a timeout, a lost response or an indeterminate receipt, keep
  the quote ID and read the receipt on the issuing node. A missing receipt
  immediately after interruption is inconclusive. Do not resubmit blindly.
- If still unresolved, inspect the outer transaction on the chain, compare
  the caller, contract, amount, recipient and quote ID, then check the
  `wallet-QUOTE_ID` run directory and report store. A crash or an uncertain
  chain response can require manual reconciliation. There is no automatic
  resubmission, resumption of interrupted work or second charge.

## Regression tests

Run the wallet policy, browser authentication, external spend, payment and
verification EUnit tests with the project's test dependencies. The new
`damage_wallet_verification_tests` start an isolated loopback Cowboy listener,
sign real login and payment proofs and substitute the chain and report store.
The `damage_ae_external_spend_tests` exercise the actual transaction builder
and signer against a simulated node.
