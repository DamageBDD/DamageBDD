# Owner-authorized autonomy validation

The component validation run passed **145 EUnit tests across 21 test modules**.
The 31 project source modules selected for this pipeline and its dependencies
compiled with warnings treated as errors, both with and without `TEST` enabled.
This used Erlang/OTP 25, ERTS 13.2.2.5, on Linux. It is not an OTP 28 umbrella
build or a deployment certification for the target machine.

## Executed checks

| Area | Tests | Exercised behavior |
| --- | ---: | --- |
| Command, builder and Git | 15 | Literal argv, cleared environment, deadlines/output bounds, strict build-stage failure gates, real local bare-Git publication/promotion/replay, managed checkout fast-forward and dirty checkout refusal |
| Controller | 8 | Revision-aware workflow identities, checkpoint caller ownership, durable pause/checkpoints, authenticated monitoring outcomes, finalization retries, restart boundaries, worker death with the controller, outcome collection after revocation, forged receipt rejection |
| Delivery and anchor intents | 12 | Signed local package/handoff, artifact tampering and revocation, durable NFT intent reconstruction, journal gates, grant revision checks, bounded retries and confirmation rechecks |
| Authority and journal | 26 | Owner capability, scope/revision/protected paths, concurrent quota reservation, durable budgets, local and external revocation, interrupted audit, hash-chain replay, signatures, key permissions, malformed/truncated state rejection |
| Inference receipt protocol and audit timeout | 30 | Explicit duplicate-cost acknowledgement, attempt/token/owner checks, stale worker exclusion, orphan drain requirements, cached completion preservation, durable receipt history, managed timeout precedence |
| Automatic inference recovery | 14 | Bounded discovery, retry age/attempt/quota gates, no age-based live-worker recovery, drain/restore, operator edit preservation, interrupted-drain recovery, real authority/journal integration and quota persistence across restart |
| Patch manager | 23 | Generation admission and fresh authority checks, stable incident budgets, protected source denial, source identity/preflight/orphan handling, retry exhaustion and persistence failure propagation |
| Release package and NFT lifecycle | 12 | Canonical JSON/signature vector, Ed25519 tamper checks, artifact/runtime/path checks, serialized transaction fee bound, ambiguous submission restart, confirmation/reorg handling and revocation |
| External maintenance executor | 5 | Request authentication, archive validation, actual local HTTP version checks, activation/rollback/replay, interrupted activation recovery, outbox reconstruction, queued and durable revocation |
| **Total** | **145** | |

The final controller/delivery changes were recompiled in both modes and their
20 tests were rerun after the combined suite. Those tests also passed.

The tests ran in a fresh output directory using actual JSX and Meck dependencies.
Project compilation used:

```text
erlc +debug_info -DTEST -Werror -o <test-ebin> <source and test modules>
erlc +debug_info -Werror -o <production-ebin> <source modules>
erl +S 2:2 -noshell -pa <test-ebin> -eval '<EUnit invocation>'
```

Expected crash reports occur when tests deliberately attempt to start services
with corrupt maintenance state, a truncated journal, or invalid signing-key
files. Those cases assert startup refusal and pass.

## Contract, cryptographic interoperability and setup checks

The release NFT contract compiled successfully with the official Sophia compiler
8.0.0, with warnings treated as errors. JSON ACI generation also succeeded:

```text
escript aesophia_cli apps/ecai/priv/contracts/ecai_release_nft.aes -e -o release.aeb
escript aesophia_cli --create_json_aci apps/ecai/priv/contracts/ecai_release_nft.aes -o release.aci.json
```

An independent Python check recomputed the exported fixture manifest's canonical
JSON SHA-256 and verified its Ed25519 signature using `cryptography`. It matched
the Erlang test vector. The fixture's public test seed is not a deployment key.

The owner setup helpers were smoke-tested with a temporary local Git repository:
actual push URL and branch discovery, grant validation, new key generation,
0700 key-directory and 0600 private-file/profile permissions, profile writing,
and refusal to overwrite an existing key directory or profile. No grant was
installed by that smoke check. `file:consult/1` parsed both application metadata
files successfully, and `git diff --check` passed.

## Scope and remaining target-host checks

These are component and local integration tests. The Git integration executes
real Git operations and the actual builder module; a fixture `rebar3` script
supplies build results/release bytes and a fixture command replaces `systemctl`.
The maintenance integration runs the actual executor and local HTTP server,
uses signed fixture packages, and substitutes `/usr/bin/true` for service control.
Manifest fixtures containing OTP 28 describe test compatibility data; the test
VM itself ran OTP 25.

No test performed a full production Rebar build, launched the native ERM approval
dialog, installed systemd/polkit rules, checked target-host account permissions,
restarted Damage, contacted an inference provider, pushed a production Git
remote, published to IPFS, or submitted a transaction to a live chain. There is
no single full-system test spanning approval, generated repair, production build,
live Git publication and real service activation. The contract compilation does
not establish deployed-contract identity or runtime chain compatibility.

Run the complete umbrella build and required test suites under the target's
pinned OTP 28 toolchain, and validate the configured accounts, shared build/stop
lock, service units, dependency cache, release compatibility and real health
endpoint before enabling the standing owner grant. The installation and owner
profile procedures are in `OWNER_AUTONOMY.md`, `INFERENCE_AUTO_RECOVERY.md`,
`RELEASE_PACKAGE_AUTONOMY.md`, `../priv/autonomy/BUILD-SERVICE.md` and
`../../erm/doc/MAINTENANCE_EXECUTOR.md`.
