%% The smoke test must never bootstrap any real service.
-module(damage_app).
-export([resume_after_unlock/0]).
resume_after_unlock() ->
    ets:update_counter(wallet_fixture, resumed, 1, {resumed, 0}),
    ok.
