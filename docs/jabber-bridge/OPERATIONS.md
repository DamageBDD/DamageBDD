# Deployment and recovery gates

## Required pre-enable tests

Compile all new Erlang modules in the real umbrella and run the included EUnit
module. Compile Sophia with your deployed compiler, inspect its ACI and verify
role checks, duplicate usernames, reserved names, deadlines, stale revisions,
capability epochs, paginated reads and tombstones. No contract bytecode is shipped.

On testnet verify the existing vanillae builder's actual return formats and gas
budget, both accepted signature formats, node network binding, canonical hash
anchoring and `/v3/dry-run` page reads. A complete snapshot is accepted as one
unit. Any page failure keeps the prior snapshot, which becomes stale. Dry-run
responses and current tip time are trusted from the configured node: this is not
a light-client cryptographic state-proof verifier.

Use ejabberd 25.08+ semantics, including `mod_private` for non-destructive bans.
Pin its API version and test the installed command JSON shapes before using real
accounts. `damage_ejabberd:normalize/3` is intentionally restrictive: unrecognised
responses fail rather than becoming success/absence. Enable the documented
X-OAUTH2 mechanism and test a real WSS login, suspension, active-session kick,
expiry, native-client login, operator-ban preservation and restart recovery.

Only these administrator commands are required by the adapter:

```
check_account check_password register get_ban_details ban_account unban_account
kick_user user_sessions_info oauth_issue_token oauth_revoke_token
```

Do not grant `unregister`, shell, generic command, password-reset or arbitrary
stanza-routing permissions. Enforce the command allowlist and source-network
restrictions at ejabberd/reverse-proxy boundaries as well as in the adapter.
Separate ejabberd `who` alternatives do not automatically require both identity
and source address; use an appropriate combined access rule. The browser receives
only a `sasl_auth` user token, never the bridge's REST administrator credential.

Use a dedicated namespace where only this bridge creates accounts. A pre-existing
account without the saved bridge credential is an ownership conflict. A public
wallet/JID binding is not proof of ownership of an unrelated existing ejabberd
account. Do not "fix" conflicts by overwriting passwords.

## Store operations

The data directory must be dedicated to this bridge; startup makes its permissions
0700 and the store 0600. The encryption key must persist across restarts and must
not be committed to source or embedded in configuration examples. The authenticated
binding includes schema version, network, registry address and domain. Changing
any of those requires a deliberate store migration/new dedicated store, not editing
the binding and ignoring decryption failure. Back up encrypted data and the vault
key through separately controlled recovery processes. No automatic key rotation
or database migration is supplied.

DETS repair is disabled so corrupt ownership data cannot be silently discarded.
A disk write failure stops the store. Restore a reviewed backup or reconcile with
an audited migration; do not delete the ownership database to force recreation.
The root is rewritten and synced for every mutation. This favours simple pilot
crash semantics over throughput. There is no automatic retention/garbage collection.

## Quarantine

An administrator write is recorded before the request. If its outcome is uncertain,
the account stays quarantined and no opposite mutation is automatically sent.
Verify the remote operation, any outstanding request, actual credential ownership,
ban state, current contract policy and sessions. Only after the request has settled:

```erlang
damage_jabber_sync:clear_unknown(<<"ak_THE_VERIFIED_OWNER">>).
```

This local operator call is not a proof by itself. Never let an automated caller
clear quarantines. Application-level single-writer configuration does not fence a
second machine that has been misconfigured with another copy of the data/key.
Use operational fencing; automated HA failover is outside this implementation.

## UI integration and shutdown

The supplied snapshot lacked the actual supervisor and dashboard entry. The
installer wraps your local callbacks instead of replacing them. Verify that your
route assembly calls damage_http:trails/0 and places the appended specific routes
before any catch-all route. Optional dashboard injection uses an explicit path.
For custom wallet auth, wire the host callback in README and dispatch the account-
changed event from every logout/switch path. Without that event, the next HTTP
request detects the owner change, but the old XMPP socket can remain connected
until credential expiry. Do not rely on a UI assertion as the only logout control.

Before disabling or rolling back workers, suspend/revoke managed accounts as
appropriate, revoke tokens and verify active resources disconnected. Removing the
source or setting enabled=false is not itself a remote credential revocation.

## Primary references used for adapter semantics

- https://docs.ejabberd.im/developer/ejabberd-api/admin-api/
- https://docs.ejabberd.im/developer/ejabberd-api/oauth/
- https://docs.ejabberd.im/developer/ejabberd-api/permissions/
- https://docs.aeternity.com/developer-documentation/protocol/consensus
- https://sdk.aeternity.io/latest/examples/node/dry-run-using-debug-endpoint/
- https://sophia-language.com/docs/sophia_stdlib.md/
- https://enacl.hexdocs.pm/enacl.html

These references informed the implementation; they are not evidence that this
bundle was compiled or exercised against a running deployment.
