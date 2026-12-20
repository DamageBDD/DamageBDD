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
The compatibility command `erm_shop_demo:start().` opens this GTKGS shop in preview mode, even with live merchant settings. Use `erm_shop_demo:stop(Pid).` to close that preview.

## WooCommerce groceries

Open **Shop → Browse WooCommerce** from Preview or choose **WooCommerce**
in the Australian grocery store selector. The default shop is
[Fruit and Veg 2U](https://fruitandveg2u.com.au/), a Sydney greengrocer.
Its public [WooCommerce Store API](https://developer.woocommerce.com/docs/apis/store-api/)
provides product data without credentials. ERM has no ordering relationship
with this shop. Only product pages are requested.

Search by product name, category or SKU. The cards show the advertised AUD
price and availability at the capture time displayed above the filters.
Unavailable items have a disabled Add button. The cart uses integer cents
from the active price, including sale prices. It excludes shipping and any
checkout adjustments. Open Food Facts estimates never override these prices.

Follow **Review cart → Try checkout → Simulate scan → Confirm demo**.
The existing grocery checkout keeps the reviewed amount fixed during the
simulation. The QR contains a local reference. The receipt records the shop
and itemised amounts and supports simulated picking and collection. No stock
is reserved, order submitted, invoice created or funds moved. The project
link is available in the cart and receipt.

### Store and network settings

For direct launch on a demo desktop, merge the following into the existing
application settings. Keep live merchant settings on a separate account.

```erlang
[{erm, [
    {shop, #{mode => woocommerce}},
    {shop_woocommerce, #{url => <<"https://fruitandveg2u.com.au">>,
                         name => <<"Fruit and Veg 2U">>}},
    {shop_catalogue_interval, 21600}
]}].
```

The store and interval above are the defaults. For a one-session test from
the running Preview desktop, use the ERM shell.

```erlang
erm_shop:close().
application:set_env(erm,shop,#{mode => woocommerce}).
erm_shop:show().
erm_shop_catalogue:status().
```

The status should show `store => woocommerce`. A successful fetch reports
`origin => woocommerce` and `last_error => undefined`. Shop retains its
existing grocery journal and internal `mode => woolworths` for compatibility.
An existing cart takes priority over the launch selection. Finish or empty
it before changing stores. When switching to another WooCommerce site, use
its public HTTPS WordPress root, including any installation subdirectory,
then reopen Shop. Omit the API path, credentials, query and fragment. The
display name is optional. Each site has separate product IDs and a private
`$XDG_CACHE_HOME/erm/shop/woocommerce-<site-key>-v1.json` snapshot.

By default ERM connects directly to public addresses on port 443, verifies
the hostname against system CA trust and rejects redirects. On networks
that require a trusted HTTP CONNECT proxy, set the ERM application option
`{shop_catalogue_proxy, "http://proxy.example:8118"}` with your proxy host
and port. This optional setting applies to both catalogue providers. The
proxy resolves the store address and must restrict destinations to public
sites. ERM still verifies TLS using the store hostname. Use a proxy without
credentials and configure trusted CA certificates in the runtime if needed.
The default `direct` setting ignores shell proxy variables.

### Coverage and recovery

- The worker requests `GET /wp-json/wc/store/v1/products` in ascending ID
  order, up to three pages of 100 simple products. It uses the active AUD
  price with two decimal places, accepting 1 to 1,000,000 cents. It skips
  products requiring options, ranges or currency conversion. Backorders
  and unsupported quantity steps cannot be added. The upper bound is 99
  units, reduced by any stricter published limit.
- The selected catalogue refreshes every six hours by default. **Refresh**
  respects a one-minute cooldown and server retry requests. WooCommerce can
  sync while Open Food Facts is waiting for a daily file or retry.
- A failed, empty or inconsistent download keeps the previous successful
  snapshot. `woo_cache` indicates a saved capture. Without one, the default
  shop can show `woo_seed`, 18 selected product records captured on
  17 December 2026 Sydney time from the public products endpoint. These are
  stored in `priv/shop/woocommerce-au.json` without images or descriptions.
  Other shops never use this selection. The window reports failures and
  the next retry time alongside the capture date.

## Australian grocery demo

Open **Shop → Try Australian groceries** in the default preview. To open this
catalogue directly, merge the following settings into the ERM application
configuration and restart the desktop. Leave any actual merchant configuration
intact on a live till. Use a separate demo session or account in that case.

```erlang
[{erm, [
    {shop, #{mode => woolworths, estimates_cents => #{}}},
    {shop_catalogue_interval, 21600}
]}].
```

For a one-session demo on a preview desktop run the following in its ERM shell.

```erlang
erm_shop:close().
application:set_env(erm,shop,#{mode => woolworths}).
erm_shop:show().
erm_shop_catalogue:status().
```

1. Start with Woolworths or select **Coles**, **ALDI**, **IGA** or **All
   Australia**. Products appear from a saved snapshot or the bundled selection
   while the background worker checks for updates. Finish or empty the basket
   before switching stores. The demo remembers the filter across restarts.
   If a catalogue has no products, try All Australia or choose the separate
   fictional samples. Those six samples never enter the Open Food Facts cache.
2. Search by name, brand or barcode, filter by category, sort, save favourites,
   inspect the estimate basis, add products and choose **Review cart**.
3. Adjust quantities and choose in-store counter or drive-up pickup. Review
   the estimated AUD total and press **Try checkout**. The support link copies
   the [project community page](https://damagebdd.com/socials.html) so you
   can send feedback or introduce a pilot retailer. It requests no payment.
4. Press **Simulate scan** to open the simulated wallet. The QR contains plain
   demo text and a random reference. No wallet, camera or Bitcoin is required.
   If qrencode is missing the simulation still works. **Back to cart** cancels
   before confirmation. The estimate stays fixed while the wallet is open.
5. **Confirm demo** saves a local itemised receipt and clears the basket.
   Advance through simulated picking, ready for pickup and collection. A
   demo pickup code appears at the ready stage. Open **Orders** to resume
   any confirmed demo after a restart. Unconfirmed attempts leave the cart
   intact. No real store, order submission, stock reservation, Lightning
   invoice or payment is involved. The separate woolworths journal under
   `$XDG_STATE_HOME/erm/shop/` rejects live events and has no CSV export.

### Product data and attribution

The catalogue contains community records from
[Open Food Facts contributors](https://world.openfoodfacts.org/data).
The bundled database in `priv/shop/off-au.jsonl` and the derived product
snapshots are offered under the
[Open Database License 1.0](https://opendatacommons.org/licenses/odbl/1-0/).
The starter file contains 238 distinct groceries selected from complete
JSON records in extracts of the [December 2026 daily data](https://static.openfoodfacts.org/data/delta/index.txt)
retrieved on 16 December. It keeps barcodes, display fields, English
categories, the Australian country tag and relevant store tags. No product
photos, contributor details, prices or stock are bundled.

| Filter | Bundled products |
| --- | ---: |
| Woolworths | 73 |
| Coles | 82 |
| ALDI | 5 |
| IGA | 1 |
| All Australia | 238 |

Store selections overlap. All Australia also includes records without a
store tag. Store matching ignores case and outer whitespace. IGA accepts
the exact IGA tag and the specific branch tag `Piedemonte's IGA`, which
accounts for the single bundled result. A tag indicates a contributor
associated a product with that store. Retailers have no connection to the
demo. The historical `woolworths` config and journal name covers every
Australian grocery selection so existing carts and receipts still load.

### Refresh and recovery

Only the selected filter refreshes on a schedule. The worker starts on first
use and continues with Shop closed until ERM exits. The default is six hours
with a configurable range of 3600–604800 seconds. Search, sorting and cart
changes are local. The client sends no cart data or credentials.

- Shop requests up to three popularity-sorted pages of 100 records, spaced
  seven seconds apart, from the [Open Food Facts search API](https://openfoodfacts.github.io/documentation/docs/Product-Opener/v2/search/get-search/).
  It checks the Australian country tag and selected store on each product,
  requires a name and numeric barcode, and deduplicates barcodes.
- On HTTP 503 without a numeric Retry-After, Shop tries the latest official
  daily change file from `static.openfoodfacts.org`. It applies matching
  changes over the existing selection and keeps up to 300 products per filter.
  This is a partial catalogue. It does not replay missed files or reconstruct
  a national inventory. A search provider backoff applies across store switches.
- The daily download can be tens of megabytes. The compressed limit is 64 MiB
  and the expanded limit is 1 GiB. Only the filtered Australian records are
  cached for reuse across stores. Set `{shop_catalogue_daily, false}` in the
  ERM application settings to skip the daily download on metered connections.
- A local Open Food Facts export can replace both network sources. Set
  `{shop_catalogue_export, "/absolute/path/products.jsonl.gz"}` and restart ERM.
  Shop reads JSON Lines or tab-separated exports with a header, plain or
  gzip-compressed. Include code, product name, countries_tags and stores_tags
  or stores. It stops at 300 unique matches. Replace the source file atomically
  when a new export is ready. The periodic worker rereads the configured path.
- HTTPS uses system CA trust and fixed Open Food Facts hosts. Review the
  [API guidance](https://openfoodfacts.github.io/documentation/docs/Product-Opener/api/)
  before deployment. Product snapshots are written atomically under
  `$XDG_CACHE_HOME/erm/shop/off-au-<filter>-v1.json` (normally under
  `~/.cache`). Failed downloads and empty results preserve the last usable
  selection. Bundled records have no sync time until an update succeeds.

Use **Refresh** or `erm_shop_catalogue:refresh().` to request an update. A
running request, a one-minute cooldown or a provider delay can defer it.
`erm_shop_catalogue:status().` reports store, origin, counts, sync phase,
error and Unix timestamps. A successful daily fallback has `origin => daily`,
`search_error => {http_status,503}` and `last_error => undefined`. The
`unchanged` flag indicates a valid daily file with no changes for this
selection. If both requests fail, the last error includes the daily failure
and the window shows the retry time.

### Demo price assumptions

AUD values are illustrative local presets for eight broad categories, with
a size adjustment when a label gives a usable weight or volume. A missing
size uses the category default. Set `estimates_cents => #{<<"000042">> => 389}`
for an example A$3.89 override by barcode. Values are integer cents in
1–1,000,000. They never enter the satoshi price or accounting fields.
A later sync may update an editable basket. Remove missing items before
checkout. Confirmed receipts retain the quote used at confirmation.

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
