# Acceptance fixtures

These are proposed HTTP acceptance contracts, not executed tests or implementations.
Only supported DamageBDD HTTP/utility steps are used. Run each .feature with a fresh
isolated runner context against a disposable test deployment. {{...}} variables are
provided by the test harness, not literal credentials committed to the feature files.

Required values:

- api_base: URL of the disposable integration service.
- fresh_owner_token: valid fixture wallet principal with no Jabber registration.
- test_localpart: unused canonical localpart, unique to this test run.
- registration_key: unique idempotency key, at least 16 characters.
- other_localpart: a different valid unused canonical localpart.
- active_owner_token: fixture principal with an active, fully synced account.
- suspended_owner_token: fixture principal with a suspended account.
- owner_a_token: fixture principal A.
- owner_b_conversation: existing private conversation owned by principal B.
- owner_a_conversation: existing private conversation owned by A.
- message_key: unique idempotency key, at least 16 characters.
- complete_empty_knowledge_request: completed A-owned knowledge-mode request with no
  retrieval matches. No model provider should have been invoked for this fixture.

The HTTP contracts are intentionally deterministic. Chain confirmation, asynchronous
worker retries and real XMPP exchanges need Common Test integration fixtures and
bounded polling; a fixed sleep is not evidence of convergence.

Use only disposable fixture credentials. Verify formatter/report redaction before
allowing any real credential near the runner's IPFS-published run directory.
