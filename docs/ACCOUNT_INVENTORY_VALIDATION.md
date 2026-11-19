# Native inventory patch validation

Prepared 11 November 2026 against the supplied DamageBDD source files and the earlier account-inventory patch.

## What was checked

- Fresh-install patch application, reverse-application check and output-tree comparison against the supplied `damage_accounts.erl` baseline.
- Upgrade patch application, reverse-application check and output-tree comparison after applying the exact earlier Node-based inventory patch.
- The two application paths produce the same native source tree.
- No `.mjs` worker/library/test files, package manifest or package lockfile remain in that tree. Server modules do not execute a shell or a port program.
- Static lexical, delimiter and exported-function-name checks of the native Erlang source/test files. **These are not Erlang parsing, compilation or execution.**
- Default live permission lists, funding routes and relay lists are empty; live execution is disabled and market rules remain unconfirmed.
- Independent Python/cryptography verification of the supplied NIP-44 conversation-key, MAC, plaintext and pinned BOLT11-signature/checksum fixtures. **This verifies fixture bytes, not the Erlang crypto implementation.** The fixtures were generated independently for these tests, not taken from an official conformance suite.
- Plain browser JavaScript syntax validation. The UI has no package imports or build step; the local validation tool is not a deployment dependency.

Detailed preparation checks are provided in the kit's `validation/` directory. Patch checks are repeatable with `git apply --check` on the appropriate baseline.

## Not run or verified

- **Erlang compilation: not run.** Neither `erl`/`erlc` nor `rebar3` was available in the preparation environment. Attempts to obtain OTP packages were blocked by unavailable DNS/network package access.
- **EUnit execution: not run.** The native test module supplies **56 test functions**. There is no claim that they passed. The previous implementation's 56 JavaScript tests do not validate this rewrite.
- The standalone OTP setup escript was inspected but not executed here.
- No full DamageBDD release build, browser/auth integration test or deployment restart test was performed.
- No live Coinstore order, cancellation, deposit query, NWC relay request, Lightning payment or provider settlement was performed.
- No live wallet interoperability, crypto-library audit, managed market-maker integration or legacy SQLite financial-journal migration was performed.

## Native tests supplied

The EUnit suite covers decimal precision, exact exchange IDs, encrypted owner binding, permissions/second-writer exclusion, credential redaction, live/observe gates, exact approval/revision/expiry checks, persistence-before-submission, execution replay, unresolved outcomes, cancellation acknowledgement, shared exchange identity, funding acknowledgement, replayed invoice hashes, preexisting deposits, payment proof/fee requirements, protocol reference fixtures, event signing/tampering, mainnet-network checks, approved-relay enforcement, daily budgets and managed-maker symbol protection.

Most controller tests use isolated in-process exchange/wallet adapters. Signed Nostr-event tests use the actual installed `nostrlib_schnorr` module; crypto tests use the actual OTP crypto implementation. Both therefore need to run successfully in your build before live enablement.

```sh
rebar3 compile
rebar3 eunit --module=damage_inventory_native_tests
```

## Release decision

**Integration candidate, disabled for live activity by default.** Passing patch application and static checks is not sufficient to fund the controller. Compile it, run native tests, review crypto/protocol handling and exercise restricted-account failure/reconciliation cases before enabling any real trade or payment.
