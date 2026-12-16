# ERM Shop

Shop runs on the merchant’s Linux desktop. A customer can choose products and
scan the invoice with their own Lightning wallet. The desktop never asks for
a wallet connection, seed or signing key. Local pickup and manual fulfilment
are the scope of this release. Use a trusted desktop account. Anyone with
access to it can see order history and change the local catalogue.

## Launch

Build from the DamageBDD root. Erlang/OTP 27 or newer is required. Install
the usual ERM GTK4 build dependencies, SVG support and the `qrencode`
executable. On Arch the two runtime packages for the artwork and QR are
`librsvg` and `qrencode`.

```sh
make -C apps/erm/c_src/gtknode4
rebar3 compile
apps/erm/test/shop_isolated/run.sh
```

For a packaged desktop, rebuild and install the user release using the existing
[packaging instructions](../packaging/userspace/README.md), then restart the
user service. Recompiling a checkout alone leaves the installed runtime unchanged.
Run `erm shop` or `erm open shop`. For an optional desktop menu entry run
`install -Dm644 apps/erm/priv/applications/erm-shop.desktop ~/.local/share/applications/erm-shop.desktop`.
From the running ERM shell, use `erm_shop:show().`, `erm_shop:status().` and
`erm_shop:close().`. Opening Shop again presents the same window.

The default is **Preview**. Try search, category filters, price sorting, saved
items, details and quantity changes with the six illustrated products. Ctrl+L
focuses search. Escape clears filters or goes back without cancelling a pending
payment. Preview stops before invoice creation and has its own local cart.
The older wx sample remains available separately.

## Configure a merchant

Merge the `shop` entry into the existing `erm` settings in
`~/.config/erm/user.config` or the active runtime’s sys.config. Restart the
user service after editing its config. The following example uses a **regtest**
merchant. Replace the paths, prices, catalogue, pickup instructions and merchant
name before accepting orders. Select `bitcoin` only for a real mainnet merchant.

```erlang
[{erm, [
    {shop, #{
        mode => live,
        merchant => <<"Example Studio">>,
        pickup => <<"Collect at the studio desk with your order number">>,
        network => regtest,
        transport => rest,
        rest => #{
            host => "localhost", port => 3010,
            ca_file => "/home/alice/.config/erm/shop/ca.pem",
            rune_file => "/home/alice/.config/erm/shop/invoice.rune"
        },
        expiry_seconds => 900,
        included_tax_bps => 0,
        products => [
            #{id => <<"mug-blue">>, name => <<"Relay mug">>, sats => 3200,
              category => <<"Desk">>, art => mug, limit => 4,
              description => <<"Cobalt ceramic, 350 ml">>},
            #{id => <<"pad-a5">>, name => <<"Grid notebook">>, sats => 1800,
              category => <<"Desk">>, art => notebook, limit => 8}
        ]
    }}
]}].
```

For a single running VM, `application:set_env(erm, shop, Options).` takes the
map above. Close and reopen Shop to reload it. Always resolve outstanding
payments before changing nodes, merchants or networks.

- **Packaged user service** uses `transport => rest`. Enable CLNRest on
  IPv4 loopback with HTTPS, a matching certificate and a dedicated restricted
  rune. Host must be `"localhost"` (DNS SAN) or `"127.0.0.1"` (IP SAN). The
  client verifies the server and only accepts fixed-length JSON responses up to
  64 KiB. Use absolute, non-symlink paths. Store the raw rune in a private
  user-owned file with mode 0600 inside a 0700 directory. Keep secrets out of
  configuration and version control. The CA must be root or user owned and
  protected from writes by other users.
- **Embedded DamageBDD** uses `transport => embedded` and the existing
  `damage_cln` service in the same VM. Omit the `rest` map. The normal standalone
  desktop does not boot DamageBDD.
- **Catalogue** accepts 1–100 unique product IDs, 1–48 ASCII letters, digits,
  hyphens or underscores, starting with a letter or digit. Set a positive
  whole-sat price up to 100,000,000. The per-order `limit` defaults to 99.
  Zero shows sold out. This limit does not track inventory across orders.
  Use `art` with `mug`, `notebook`, `tote`, `cap`, `print` or `flask`, or use
  `image` with an absolute UTF-8 binary path to a trusted local picture.
  Keep product IDs stable. Edited carts use current prices when reopened.
- **Pricing** includes any tax. Set `included_tax_bps` between 0 and 10000
  only when one inclusive rate applies to the whole order. A setting of 1000
  means 10%. Shop computes the included amount as gross × rate ÷ (10000 + rate),
  rounding half up once per order to the nearest msat. The rate never increases
  the displayed price. Pickup is free. Wallet routing fees are outside the
  merchant invoice. The merchant handles tax reporting and any required tax
  invoices separately.

The merchant needs only `getinfo`, `invoice`, `listinvoices` and `decode`.
Use these [CLN rune restrictions](https://docs.corelightning.org/reference/createrune)
for the dedicated desktop credential. The second group limits invoice creation
and lookup to Shop labels. The third limits decode to Lightning strings.

```json
[
  ["method=getinfo", "method=invoice", "method=listinvoices", "method=decode"],
  ["method=getinfo", "method=decode", "pnamelabel^erm-shop-"],
  ["method/decode", "pnamestring^ln"]
]
```

## Checkout and recovery

1. Review the cart, pickup details and exact total. Choose **Create Lightning
   invoice**. A connectivity and network check runs before the cart locks.
2. Shop saves an order ID, node ID, itemised quote and unique CLN label before
   requesting an invoice. A timeout triggers a lookup of that same label.
   The merchant’s [decode](https://docs.corelightning.org/reference/decode)
   result must validate the BOLT11 string and match the amount, destination,
   currency, memo, expiry and payment hash. The verified invoice is recorded
   before display.
3. Scan or copy the BOLT11 request. If `qrencode` is missing, use **Copy
   invoice**. Confirm the merchant, amount and routing fee in the wallet.
   Copying puts the request on the system clipboard. Clipboard managers can
   retain it. The window checks [listinvoices](https://docs.corelightning.org/reference/listinvoices)
   every three seconds while connected. **Check payment** requests an immediate
   lookup and never submits a payment.
4. The countdown hides the QR at expiry. Only the node can confirm expiry or
   payment. Closing the window pauses polling. Reopening it reconciles the
   same order before showing a QR. If the node is unreachable, connection
   checks retry every ten seconds. Keep the original node and label history
   available. Never delete an unresolved order to force another invoice.
5. For a lost response, match the label `erm-shop-<32 hex digits>` and payment
   hash on the original CLN node. If CLN no longer has the invoice, the order
   stays blocked for operator investigation. Check CLN backups before any retry.
   An expired attempt leaves the cart intact. A paid attempt with a different
   amount goes to review. Check the receipt and settle any discrepancy manually
   before releasing goods. Shop has no automatic refund or spending path.

## Books and storage

Choose **Orders → Export CSV** for a new private snapshot of all received
payments. Use the order ID and payment hash to deduplicate repeated exports.
Amounts are integer millisatoshis. The journal records customer deposits on
receipt. Record fulfilment, recognised revenue, applicable tax and any refunds
in your accounting system.

| Node result | Debit | Credit |
| --- | --- | --- |
| Exact payment | Lightning balance | Customer deposits |
| Different amount | Lightning balance, actual amount | Suspense, full actual amount |
| Unpaid or expired | None | None |

Shop stores preview and live data separately in
`$XDG_STATE_HOME/erm/shop/{preview,live}`, defaulting to
`~/.local/state/erm/shop/`. The 0700 directories contain 0600 event files and
CSV exports. Each change adds a checksummed, hash-linked event. Competing
writers cannot replace the same sequence number. Missing intermediate records,
invalid transitions or failed writes block checkout. Close competing sessions,
check disk space and permissions, and reopen to replay the journal.

Back up the full directory alongside CLN records. Files contain purchase details
and BOLT11 requests in plaintext. No payment preimages or rune contents are
included. The chain detects corruption and gaps but cannot detect replacement
of the entire history or removal of the newest entries. Restrict filesystem
access and reconcile against the merchant node. The journal grows with use
and replays from the start. It is intended for one local till.

## Test before deployment

`apps/erm/test/shop_isolated/run.sh` uses an isolated in-memory CLN fixture,
a local TLS test server and the GTKGS event backend. It also tests the real
QR encoder when installed. No test sends funds. Before going live, complete
a regtest checkout on your own node, close and reopen during an outstanding
order, let a second invoice expire, and compare the receipt and CSV to CLN.
