# Superhero DAMAGE / AE pool from the Erlang shell

**Keep legacy DAMAGE out of the pool.** V1 debits the initiating account on transfer. The Superhero pair and router need to transfer from their own balances. A successful allowance or deposit alone can leave the pool unable to pay out. This module blocks V1 creation, additions, removals and new approvals. It permits inspection and revocation of existing router allowances.

The commands use the DamageBDD node wallet and the existing AE node pool, nonce lock, fee calculation and signer. No daemon starts. This code never burns V1, deploys contracts, claims V2, changes customer balances or enables Coinstore. Exchange inventory and its trading budget are separate. Choose amounts independently. The opening ratio sets the initial pool price and can be traded against immediately. A pool you seed supplies no independent valuation for your market maker.

## Start with read-only checks

Apply the pool patch at the repository root. Run these tests in the full project with the installed AE dependencies. The wire test uses the project's actual FATE codecs without a node or wallet.

```sh
rebar3 compile
rebar3 eunit --module=damage_mm_aedex_tests,damage_mm_aedex_math_tests,damage_mm_aedex_plan_tests,damage_mm_aedex_chain_tests,damage_mm_aedex_wire_tests
```

In a freshly built DamageBDD shell, inspect the settings and the local journal. The sample estimate is arithmetic only. The numbers illustrate decimal formatting.

```erlang
damage_mm_aedex:contracts().
damage_mm_aedex:journal().
damage_mm_aedex:estimate_create(<<"2">>, <<"1">>).
damage_mm_aedex:status().
```

The first three commands work offline. Status needs a configured public node wallet address, a mainnet account with AE and a trusted synchronized node offering V3 account-by-hash reads and sequential dry runs. Reads do not sign. The simulations use the real account balance and can require additional headroom for simulated gas. A missing public dry-run endpoint, an incompatible codec or an inconsistent result blocks the operation.

Check the returned owner, network, asset contract, allowances, balances, pool ID, reserves, LP balance, share and blockers. The fixed `damage` in `contracts/0` always identifies V1. The effective token is in `status/0` under `asset`. Amounts are decimal binaries, with up to 8 significant fractional digits for DAMAGE and 18 for AE or LP. The displayed AE per DAMAGE is truncated at 18 decimals. Calculations use integer base units.

## Separate V2 cutover

Use only after contract review, migration rehearsal and independent verification of the canonical deployed V2. The separate migration draft documents the requirements. Verify the [Superhero mainnet addresses](https://developer.superhero.com/defi/) and [pool operations](https://developer.superhero.com/defi/pools/) against the deployed contracts. Rehearse the router and both swap directions on an isolated chain before mainnet use. The shell adapter itself accepts only ae_mainnet.

Here `V2` must be the separately validated contract ID as a binary. `ReviewedDigest` must come from an independently verified build or deployment record. Compare it to the lowercase SHA-256 hex of the decoded contract bytecode from the node. Copying the node result into configuration without verification defeats the pin.

```erlang
damage_mm_aedex:inspect(V2).
ok = application:set_env(damage, aedex_token,
    #{mode => migrated, contract => V2, code_sha256 => ReviewedDigest}).
damage_mm_aedex:status().
```

The setting is local to this runtime. To persist it use the same map under `damage` in release configuration. Leave the app's existing payment token setting alone. The manager checks the hash, symbol DAMAGE, eight decimals and legacy_token() link on each snapshot. Changing this setting never moves tokens. The wallet needs its own migrated DAMAGE and native AE for deposits and fees.

## Preview one operation

Bind `Damage`, `Ae` and `Lp` to decimal binaries you have chosen. Pick one command. Previews are unsigned. The integer 50 means 0.50% slippage and illustrates the 0–100 basis point range.

```erlang
damage_mm_aedex:create_preview(Damage, Ae).
damage_mm_aedex:add_preview(Damage, Ae, 50).
damage_mm_aedex:remove_preview(Lp, 50).
damage_mm_aedex:remove_preview(all, 50).
damage_mm_aedex:revoke_preview(damage).
damage_mm_aedex:revoke_preview(lp).
```

Creation requires an absent pair, exact opening amounts and a permanent lock of 1,000 LP base units. The router creates and funds the pair in the same transaction. Another party can create the pair between review and mining. The router enforces amount limits, with no on-chain guarantee of being first. The lock parameter does not guarantee a minimum number of LP tokens to the depositor.

Additions take maxima within 1% of the observed reserve ratio. Review the actual expected inputs, minimums and any potential excess approval. Removal uses your own LP and pays the same wallet. Deposits simulate adding and withdrawing the resulting LP and check the DAMAGE balances of both wallet and pair. Unexpected minting, fee dilution, rounding differences or other simulator mismatches block the preview. This rehearsal cannot guarantee subsequent execution.

## Review and submit

Capture your chosen preview. For example, when creating a pool after the separate cutover, use the following.

```erlang
{ok, P1} = damage_mm_aedex:create_preview(Damage, Ae).
io:format("~p~n", [P1]).
```

Verify `owner`, `asset`, `router`, `contract`, `step`, `amounts`, `attached_ae`, `maximum_network_cost_ae`, `maximum_debit_ae`, `nonce` and the expiry. Fees and debits apply to this one transaction. Approvals can persist even if a later deposit or withdrawal fails. Never pass a private key into the shell. After review, bind `ReviewedHash1` manually to the printed 64-character `confirmation` binary for that preview.

```erlang
damage_mm_aedex:confirm(P1, {confirm_aedex, ReviewedHash1}).
```

**This is a live mainnet write.** One confirmation authorizes one transaction. Review expires after 120 seconds and the transaction TTL is bounded at three key blocks from preview. Confirmation rechecks the wallet, parameters, balances, gas price, nonce, pool and exact bytes. After a change or expiry get a fresh preview.

If `requires_new_preview` is true, the step authorizes only the required DAMAGE or LP allowance. Wait for a mined success, check status and repeat the original preview with a new variable. Review and confirm the new hash separately for the router call. A larger existing allowance requires a separately confirmed revoke first. Check for and revoke residual allowances when finished.

## Recovery

Use a single writer and durable, private storage for `mm_state_dir`. The checksummed file `aedex-mainnet.v1` stores the pending hash before POST and the last 32 terminal records. Keep the same state directory and wallet through restarts.

```erlang
damage_mm_aedex:journal().
damage_mm_aedex:reconcile().
damage_mm_aedex:status().
```

Reconciliation checks the original transaction and call receipt and updates the local journal. It never resubmits. A mined revert can cost fees. A mined result is an inclusion observation. Wait for adequate chain confirmation and verify wallet, pool and allowance changes independently before proceeding.

On a timeout, process crash or missing response, **do not retry a transaction or delete the journal**. An unresolved hash blocks further writes including revocation. A crash between checkpoint and POST can leave no network transaction. For `missing_after_ttl` or `mined_result_mismatch`, stop and compare the hash, owner, nonce, contract, TTL, chain history and token balances on independently synchronized nodes. Preserve the journal for manual recovery. This tool deliberately has no force-clear command.
