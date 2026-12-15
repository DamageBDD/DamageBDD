# Signed release packages and NFT publication

This implementation adds immutable packages and optional Aeternity anchoring to
the owner-autonomy workflow. Neither an NFT nor a signature is a substitute for
the required compile and EUnit evidence or the maintenance agent's health checks.

## Package contract

`ecai_release_package:example/0` shows the exact manifest schema. Replace its
example values with measured build outputs; it is not a deployable release.

The APIs are:

```erlang
{ok, Envelope0} = ecai_release_package:create(Manifest),
{ok, Envelope} = ecai_release_package:sign(Envelope0, KeyId, PrivateSeed32),
{ok, Bytes} = ecai_release_package:export(Envelope),
{ok, Manifest} = ecai_release_package:verify(Envelope, #{KeyId => PublicKey32}).
```

The signing seed is an Ed25519 32-byte seed; the public key is 32 bytes. These
keys are separate from the Aeternity account signer. Keep the seed outside the
repository, candidate environment, public packages, and workflow events. The
delivery configuration loads it from a private file. The maintenance service
has only the trusted public keys.

`release_id` is lowercase SHA-256 of the normalized manifest's canonical JSON.
Object keys are UTF-8 binaries sorted by byte value; arrays retain order;
integers use JSON decimal encoding; strings use JSX escaping. Floats and null
are not accepted. Duplicate JSON keys, unknown fields and duplicate artifact
names are rejected. The release ID, signatures, NFT transaction and deployment
events are outside the manifest payload. The Ed25519 signature signs canonical
JSON containing the signature domain, envelope schema, release ID and key ID.

`verify_directory(Directory, TrustedKeys, Runtime)` reads `release.json`, checks
the signature, streams each artifact's SHA-256, checks its byte count, verifies
the offline manual and requires a matching runtime. The runtime map contains
`os`, `arch`, `otp`, `nif_abi`, `data_schema` and `config_schema`. Artifact names
are flat safe basenames. Symlink artifacts are rejected. The maintenance agent
copies files into its protected staging area before verifying, then separately
validates the OTP archive entries before extraction.

Packages may declare OTP tar, Debian and Arch artifacts. The supplied local
maintenance executor activates **OTP tar archives only**. Declaring a different
format does not add an installer. Required compile and EUnit check entries must
both say `passed`; skipped or failed evidence cannot be sealed as eligible.

## Public IPFS publication

Public publication requires the standing grant's `publish_package` action and
`nft.publish_public => true`. Artifact and manual CIDs are obtained before signing,
so their IPFS URIs are immutable manifest fields. `publish_file/1` performs the
I/O after the caller's policy check: it adds a local regular file, streams the
result back through `damage_ipfs:sha256/2` with a byte limit, rechecks the source,
and registers a durable `pin_async/1` intent. This requires the current Damage
IPFS facade; there is no silent fallback to an unchecked public gateway.

The signed `release.json` is published separately, and its URI is bound to the
NFT. Pin registration is a retention request, not a promise of permanent or
off-machine availability. Keep verified local packages for offline rollback.

## Release NFT configuration

NFT publication is disabled until the operator has deployed the included
`ecai_release_nft.aes` contract, validated it on the selected network, and pinned
its contract and accounts in the standing grant. The explicit local helper
`ecai_release_nft:deploy/0` deploys a new registry through the existing secrets
provider; the autonomous controller never calls this helper.

Required application environment:

```erlang
{autonomy_trusted_release_keys, #{<<"owner-release-key">> => PublicKey32}},
{release_nft, #{enabled => true,
    network_id => NetworkId, contract_id => ContractId,
    issuer => IssuerAccount, recipient => RecipientAccount,
    confirmations => RequiredKeyBlockConfirmations,
    gas_limit => ExecutionGasLimit, gas_price => GasPriceAettos,
    tx_fee_aettos => TransactionFeeAettos}}
```

The values above must be measured/configured for the selected network; the code
does not guess a fee or universal confirmation count. Grant scope pins all four
of `network_id`, `contract_id`, `issuer`, `recipient`. The grant also supplies
`nft.max_fee_aettos` and `limits.mint_release_daily_fee_aettos`.

`ecai_release_ae_chain` uses the existing `vanillae` prepare/build/sign/post
path. Before signing, it deserializes the exact contract-call transaction,
checks caller and contract, enforces zero transferred amount, verifies fee,
execution gas and gas price, and requires:

```
transaction_fee + execution_gas_limit * gas_price <= authorized_maximum
```

It never automatically raises the fee or wraps the call in a paying-for
transaction. A too-low gas limit or fee can fail; that becomes an observable
pending/reconciliation condition. The complete allowance is conservatively
reserved before preparation. Ambiguous responses do not refund or re-reserve it.

The deterministic publication key binds protocol, network, contract, issuer and
full release digest. The contract stores the immutable digest, URI, original
issuer and recipient; repeating the key with any different binding aborts.
It also prevents a different key minting the same release digest twice. Token
ownership can transfer, while the release receipt remains unchanged. Ownership
does not grant installation authority.

## Recovery and traceability

The service persists signed transaction bytes and the actual transaction hash
before broadcasting. A timeout produces `reconcile_required`, never a fabricated
confirmation. A 30-second timer processes one anchor at a time and reads the
current chain receipt. It may rebroadcast **identical signed bytes** up to three
times, at least 60 seconds apart, under a still-active grant; it never creates a
replacement transaction after an ambiguous post. After that it keeps reconciling
without another automatic broadcast. A shared signer nonce collision may require
one operator resolution; no automatic nonce replacement is attempted.

Anchors distinguish `prepared`, `submitted`, `awaiting_confirmations`,
`confirmed`, and `reconcile_required`. Reconciliation compares the complete
receipt binding and the configured key-block confirmation threshold. A receipt
that disappears after confirmation returns to reconciliation. Historical
`confirmed` events remain in the journal; they are not rewritten.

Inspect using:

```erlang
ecai_release_nft:status().
ecai_release_nft:get(OperationId).
ecai_release_nft:reconcile(OperationId).
ecai_workflow_journal:events(WorkflowId).
```

Rollback references the already-issued release identity and does not remint it.
The local install policy may allow a signed package while anchoring is pending;
the UI must continue to show the pending state. Chain downtime does not block
recovery to an eligible cached release.

## Validation boundary

The Erlang modules compile, and the Sophia contract compiles locally with the
official `aesophia_cli` v8.0.0 compiler. The package/NFT EUnit suites exercise signatures,
tampering, artifact corruption, runtime mismatch, unsafe files, bounded serialized
transaction fields, lost post responses, restart persistence, exact bindings,
confirmation thresholds, reorganization and revocation. Chain tests use an
explicit fake adapter. They do not establish that a contract has been deployed,
that a live mint succeeded, or that a selected fee is sufficient. Exercise the
compiled contract and native signer on the intended network before granting minting.
