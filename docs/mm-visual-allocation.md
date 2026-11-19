# Visual node treasury allocation

## Install and scope

Apply `damagebdd-mm-visual-allocation.patch` on top of the allocation dashboard patch.
The treasury, funding-enable, client-ID, submission-receipt and test-only fixes stay in
place. This patch does not modify maker configuration, exchange credentials, order
journals, submission handling, wallet transfer authority or unknown-order recovery.

```bash
git apply --check ~/Downloads/damagebdd-mm-visual-allocation.patch
git apply ~/Downloads/damagebdd-mm-visual-allocation.patch
bash scripts/test_mm_visual_allocation.sh
# Optional mocked browser test:
python3 scripts/test_mm_allocation_ui.py
```

Restart using the successfully built node to install the new supervised balance
reader and additional handler route. Retain all journals and the saved BTC pause.
Do not overwrite files manually if `git apply --check` reports source drift.

Open `/dashboard/node/allocation` on the same node host and port, authenticated as
a node administrator. Refresh the page after restarting. The existing dashboard
sidebar link is unchanged.

## What is displayed

- **DAMAGE maker:** quoting/paused/blocked state, latest strategy order count and
  cycle failures. A successful quoting cycle is not a fill confirmation.
- **BTC replenisher:** blocked cleanup takes priority over running/enabled flags.
  Unresolved order evidence remains under Diagnostics. No reset/enable control is
  added; depositing BTC does not resolve a missing submission.
- **Deposit and settlement:** current top-up state and the read-only monitor.
- **Network route:** effective direct/SOCKS5/unknown route and whether it is inherited
  or explicit. An absent MM override with inherited `none` is displayed as direct.
- **Node BTC:** total on-chain output balance, confirmed unreserved balance,
  confirmed reserved balance, and pending/below-confirmation outputs.
- **Lightning local balance:** a separate display of CLN's `our_amount_msat`, NOT
  total channel capacity or guaranteed routable spending capacity. Displayed sats
  are rounded down; the tooltip includes exact millisatoshis. This never enters
  allocation sizing and is not added to the on-chain total.
- **Allocation capacity:** the existing allocator's native-SegWit input selection,
  protected untouched-output reserve and maximum fee allowance. This can be zero
  even when total on-chain funds are positive.

The displayed pending bucket includes immature outputs and confirmed outputs below
the chosen minimum confirmation count. Its reserved subset is not counted twice.
Spent outputs are excluded. Missing data is shown as unavailable, not zero.
Balances are not a statement that funds are unencumbered by user/customer liabilities.
Only treasury-owned funds should be allocated.

## Visual controls

Sats/BTC/% unit selectors, a percentage slider, and 5/10/25/50% presets modify only
local draft controls. Changing units clears the old value instead of reinterpreting
it. The allocation ring shows transfer, fee allowance and remaining input capacity;
reserve and excluded funds are outside that ring. Exact fields remain available
for reserve, fee cap, fee-share cap, urgency and minimum confirmations.

All amount arithmetic uses integers/BigInt and decimal strings. Floating numbers
are used only for visual ring/bar proportions. Percentage sizing uses the existing
server definition: eligible input capacity minus the absolute fee allowance.
Both the absolute and proportional fee cap apply. Live deposit minimums are still
validated by the server preview, not guessed by the browser.

The transfer flow is unchanged:

1. **Preview allocation:** exchange destination/account and fresh wallet validation;
   no input reservations or broadcast.
2. **Prepare & review exact fee:** reserves inputs. The exact amount, address and
   transaction fee must be reviewed again; a percentage can resolve differently
   when the live wallet changes.
3. **Approve & send BTC:** separate unchecked-by-default approval, expiring with the
   server preparation. A double click cannot issue a second request. This is one
   explicit transfer, not a recurring wallet-spending grant.
4. **Exchange credit:** broadcast and exchange credit are distinct. Unknown outcomes
   remain unresolved; reload recovers the operation without replaying a send.

A prepared transaction uses its original sizing snapshot in the allocation ring.
The wallet panel may meanwhile show the newly reserved inputs; these are not new
or extra funds. Failed or stale balance observations disable new preparation.
Existing prepared transactions still require exact explicit approval and server
revalidation. Changing inputs invalidates the prior preview.

## Balance reader and API

New supervised module: `damage_mm_allocation_balance`.

```erlang
%% Read-only cached snapshot; no trading or wallet mutations.
damage_mm_allocation_balance:snapshot().
damage_mm_allocation_balance:snapshot(#{
    reserve_sats => 100000,
    max_fee_sats => 1000,
    minconf => 1
}).
```

A single monitored task samples `cln:getinfo()` and `cln:list_funds()` on each poll.
Tasks have a 12-second deadline, with polling scheduled 30 seconds after completion.
Snapshot age is based on receipt-start monotonic time and must not exceed 60 seconds.
Timeouts preserve the original observation timestamp and mark cached data stale.
If the reader has not observed a balance, it returns loading/unavailable without
inventing a zero. Read-only cache is in memory; restart requires a fresh observation.

The HTTP endpoint is `POST /api/admin/mm/allocation/balance`, accepting only
`reserve_sats`, `max_fee_sats`, and `minconf`. It inherits node-admin authorization,
same-origin CSRF validation, JSON/size checks and no-store headers. POST is used for
bounded sizing parameters, not a wallet mutation. No address, node selection,
credentials, raw UTXOs or generic RPC arguments are accepted or returned.

Normal status reads are separate from wallet sampling and remain responsive when
CLN is unavailable. The page polls cached status/balance while visible, but never
previews, prepares or confirms on a timer. The original server-side prepare/send
checks remain authoritative regardless of cached display values.

## Source reference

The wallet interpretation follows CLN's `listfunds` response: outputs have
amount_msat/status/reserved, while channels have local `our_amount_msat` separately.
https://docs.corelightning.org/reference/listfunds

## Validation boundaries

Provided tests include exact arithmetic/property tests, strict balance/HTTP EUnit
cases and mocked Chromium desktop/mobile flows. Browser tests inject fixtures into
`about:blank` and exercise the shipped JS/CSS; they do not validate live HTTP auth,
CSP enforcement, RPC availability, exchange behaviour, or the deployed Erlang code.
No real balance is supplied with the package; screenshots are labelled synthetic.

Run the Erlang build and EUnit suite in the repository before deploying.
