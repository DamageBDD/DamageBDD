%% Unlock the existing node identity and resume Damage's deferred startup.
-module(damage_node_unlock).
-export([status/0, unlock/1, resume_after_unlock/0]).

-spec status() -> {ok, locked | unlocked | uninitialized} | {error, unavailable}.
status() ->
    try secrets:node_unlock_status() of
        {ok, State} when State =:= locked; State =:= unlocked; State =:= uninitialized ->
            {ok, State};
        _ -> {error, unavailable}
    catch _:_ -> {error, unavailable}
    end.

-spec unlock(binary()) -> ok | {error, password_required | uninitialized | invalid_password | unavailable}.
unlock(Password) when is_binary(Password), Password =/= <<>> ->
    %% secrets validates and caches the signing keypair before returning ok.
    %% Keep the keypair and password out of all responses.
    try secrets:unlock_existing_node(Password) of
        ok -> resume_after_unlock();
        {error, missing_keypair} -> {error, uninitialized};
        {error, invalid_password} -> {error, invalid_password};
        _ -> {error, unavailable}
    catch _:_ -> {error, unavailable}
    end;
unlock(undefined) -> {error, password_required};
unlock(<<>>) -> {error, password_required};
unlock(_) -> {error, invalid_password}.

resume_after_unlock() ->
    %% The identity is unlocked even if a deferred subsystem cannot start.
    try damage_app:resume_after_unlock() of
        _ -> ok
    catch _:_ ->
        logger:warning("Could not schedule deferred Damage startup after unlock"),
        ok
    end.
