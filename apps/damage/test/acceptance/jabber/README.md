# Disposable integration fixtures

These four HTTP scenarios are included, **not executed**. Enable the bridge in an
isolated environment; seed two authenticated owners and an owned conversation.
Inject api_base, fixture_token, other_fixture_owner, other_fixture_conversation,
forged_owner_key and reserved_name_key through the runner's existing context.
Execute each scenario with a fresh HTTP context so bearer headers do not bleed
into the unauthenticated case. Use disposable tokens: the project runner can
publish run artifacts to IPFS. Do not print response bodies containing credentials.

The original eight proposal scenarios remain in docs/jabber-bridge/design/features;
they are not automatically enrolled into existing CI and some proposal fields now
differ. See RUNTIME_API.md and the runtime schemas rather than treating the old
OpenAPI proposal as the deployed interface.
