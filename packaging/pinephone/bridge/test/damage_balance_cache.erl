%% No provider calls during the phone login smoke test.
-module(damage_balance_cache).
-export([wallet_snapshot/3]).
wallet_snapshot(Address, managed, false) ->
    #{address => Address, updated_at_ms => 1000, damage => 100000001,
      ae => 1230000000000000000, balance_msat => 321,
      stale => ets:member(wallet_fixture, stale)}.
