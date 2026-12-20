%% Smoke-test double, loaded only into the test VM. No data is persisted.
-module(secrets).
-export([node_unlock_status/0, set_node_password/1, unlock_existing_node/1]).
-export([node_wallet_address/0, salted_hash/1]).

node_wallet_address() -> {ok, <<"ak_16qJFWMMHFy3xDdLmvUeyc2S6FrWRhJP51HsvDYdz9d1FsYG">>}.
salted_hash(Password) -> crypto:hash(sha256, Password).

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
