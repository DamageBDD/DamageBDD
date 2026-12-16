# LodgeiT 1.7.9 release checks

From a clean checkout run `bash bin/check-lodgeit-179.sh`. It builds the current commit in a new private directory with a local version tag. It runs the focused EUnit and packaging checks, then verifies the release descriptor, application version, embedded Git SHA, production marker and advertised NWC methods. It leaves the directory available for inspection. Remove that directory when finished. Tag the same reviewed commit in the original checkout only after the script succeeds.

## Wallet restrictions

The hosted NIP-47 wallet service is read-only for all sessions, including earlier wallets. It accepts signed requests addressed to the configured wallet. Both subscriptions use one listener. The service advertises `get_info`, `get_balance`, `list_transactions` and `lookup_invoice`. Invoice lookup matches a payment hash to a reference in the client's recent ledger history, up to 100 transactions within the middleware scan window. It may miss older or pending invoices. It never lists the node's invoices. A missing history entry cannot establish nonpayment.

The dedicated ledger uses unsigned policy and balance reads. Other ledgers keep their previous balance source. Local revocation and identity mismatches block access. Earlier contracts and mappings stay in place. NIP-47 spending needs a durable reservation, enforceable debit, replay protection across restarts and reconciliation of ambiguous Lightning results before it can return. NIP-47 invoice creation needs verified credit delivery to the correct wallet. External Lightning wallets can still pay execution challenges. This change does not switch off ordinary L402 invoice generation or alter the separate top-up endpoint.

## Staged verification

Keep the existing five deployment pins, global `operator_signed` mode and registry auto-initialization disabled. Leave `nwc_l402_new_wallets_acceptance` absent on disk and at runtime. This profile isolates server-signed registration for new wallets. Never replace the default ledger mapping to turn it on. The patch neither sets nor clears an existing acceptance value. Before restarting, drain requests and reconcile outstanding proofs, invoices and top-ups. Do not roll back to a spend-enabled listener while it is connected to relays.

Check the released SHA and `prod` on the deployed endpoint. A metrics scrape and version request should each add exactly one HTTP event in a quiet window. Verify invalid mint input returns 400, the staged valid request returns 503 without a challenge and the mint invoice count stays unchanged. The unsigned staged check can identify a failed step in the operator console. An HTTP client gets no private diagnostics. Capture two unpaid execution quotes and verify two challenges, zero payments and zero runs. Check an earlier wallet from an independent NIP-47 client.

Staged success proves neither new wallet delivery nor paid execution. Keep any paid tests separate and explicitly authorized. Reconcile the previously charged mint and recover the original report or provide a verified replacement link separately. HTTP 400 on the malformed link only verifies input handling.
