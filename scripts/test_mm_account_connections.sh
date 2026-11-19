#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
node --check apps/damage/priv/ui/account-exchange/app.js
node --input-type=module --check < apps/damage/priv/ui/treasury-allocation/app.js
node --test scripts/test_mm_account_connections.mjs
rebar3 compile
rebar3 eunit --module=damage_account_exchange_tests,damage_inventory_native_tests,damage_wallet_policy_tests
