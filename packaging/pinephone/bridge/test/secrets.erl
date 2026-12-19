%% Smoke-test double, loaded only into the test VM. No data is persisted.
-module(secrets).
-export([node_unlock_status/0, set_node_password/1, unlock_existing_node/1]).

node_unlock_status() ->
    case ets:lookup(wallet_fixture, initialized) of
        [] -> {ok, uninitialized};
        _ -> {ok, unlocked}
    end.

set_node_password(<<"Test!987">>) ->
    true = ets:insert_new(wallet_fixture, {initialized, true}),
    ok.

unlock_existing_node(<<"Test!987">>) -> ok;
unlock_existing_node(_) -> {error, invalid_password}.
