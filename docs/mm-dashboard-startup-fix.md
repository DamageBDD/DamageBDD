# Treasury dashboard startup fix

Applies **after damagebdd-mm-visual-allocation.patch**. No trading, funding,
allocation, journal, wallet, NWC, authentication or CSRF policies are changed.
The only Erlang change permits the new `bootstrap.js` asset through the existing
node-admin-only handler.

## Confirmed reproduction, not a claim about the user's unobserved browser

The previous app executes `crypto.randomUUID()` before event binding or fetch.
When it throws, the surrounding catch calls the same function again. Chromium
on a native insecure `about:blank` fixture reproduced:

```
crypto.randomUUID is not a function
API calls: []
notice: Loading status. Opening this page never moves funds.
```

The prior browser test silently installed a randomUUID polyfill and pasted
modules together. It therefore missed this failure and module-asset failures.
The actual screenshot does not include a console stack or browser origin;
missing/denied JS files or other failures can also leave the initial screen.

## Changes

- Generate UUIDv4-shaped request IDs with native randomUUID when available,
  otherwise cryptographically strong getRandomValues. Never use Math.random,
  timestamps or a server credential. Existing valid session request IDs persist.
- Separate storage failure from random-source failure. Without strong randomness,
  status/balance monitoring still works but allocation actions remain disabled.
  Invalid stored IDs are not silently replaced.
- External bootstrap catches module load/import errors and a 20-second module
  startup deadline. Late modules cannot activate after a boot timeout.
- A missing, unauthorized, incorrect-MIME or syntactically invalid module now
  gives a visible startup error. If bootstrap.js itself cannot load, check its
  HTTP response in browser DevTools. The HTTP handler must be updated too.
- Read failures show HTTP/authentication, response-type/envelope, JSON or timeout
  errors. They cannot remain as an indefinite 'Loading' screen or fake zeros.
- Existing 15-second status/balance request timeouts and explicit approval remain.
- Correct the old browser test: use real external module files and native browser
  crypto, not a UUID polyfill or concatenated/pasted modules.

Use HTTPS (or a securely forwarded local development endpoint) for administration.
An RNG compatibility fallback does not encrypt an HTTP session.

## Install from the repository root

```bash
PATCH="$HOME/Downloads/damagebdd-mm-dashboard-startup-fix.patch"
git apply --check "$PATCH" && git apply "$PATCH" &&
bash scripts/test_mm_dashboard_startup.sh
```

After a successful build, the existing node can load the stateless asset handler:

```erlang
l(damage_mm_allocation_http).
```

No live maker restart, new trading enable call or journal reset is required.
Reload `/dashboard/node/allocation` with browser cache bypass (Ctrl+Shift+R).
When using a separate installed release, deploy this compiled handler and assets
into that release first; a different development checkout is not the deployment.

Check DevTools Network for 200 + JavaScript MIME for bootstrap.js, app.js and
model.js. The status request is GET /api/admin/mm/allocation/status. The read-only
balance request is POST /api/admin/mm/allocation/balance with the existing
same-origin session/CSRF checks. A 401/403 requires a valid node-admin session;
never remove authorization to make monitoring work. A status HTTP 200 does not
mean every trading component is healthy. The unknown BTC order remains blocked.

## NWC warning boundary

The supplied damage_nwc_http account_registry_reader_keypair path requires a
local identity_server account with a reader private key. notfound returns
no_user_registry_reader_key. In the latest-damage archive,
ensure_registry_ct_live logs this warning, then returns {ok, RegistryCt}.
The treasury asset/status/balance handlers do not call this NWC path. The supplied
log does not identify which request triggered it. This patch neither suppresses
that warning nor invents a reader key, deploys contracts, or changes ledger mode.

## Tests and scope

```bash
node --test scripts/test_mm_dashboard_startup.mjs scripts/test_mm_allocation_model.mjs
python3 scripts/test_mm_dashboard_startup.py
python3 scripts/test_mm_allocation_ui.py
```

Browser tests serve only local fixture JS and synthetic API responses. They do
not authenticate to a real node, use a wallet or call Coinstore. Opaque-origin
fixtures require test-only CORS headers on intercepted JS; production CSP/CORS
and same-origin authentication stay unchanged. This is not production CSP or
Cowboy integration coverage. Erlang compilation/EUnit must run in the repository.
