%% Only a desktop worker in the Damage VM can use the embedded service.
%% The packaged user session always goes through its scoped local bridge.
-module(erm_node_unlock_client).
-export([status/0, unlock/1]).

-spec status() -> {ok, locked | unlocked | uninitialized} | {error, atom()}.
status() -> request(node_unlock_status).

-spec unlock(binary()) -> ok | {error, atom()}.
unlock(<<>>) -> {error, password_required};
unlock(Password) when is_binary(Password) -> request({node_unlock, Password});
unlock(_) -> {error, invalid_password}.

request(Operation) ->
    WasSensitive = process_flag(sensitive, true),
    try
        case {whereis(erm_user_sup), whereis(damage_sup)} of
            {undefined, Damage} when is_pid(Damage) -> embedded(Operation);
            _ -> bridge(Operation)
        end
    catch
        _:_ -> {error, unavailable}
    after
        process_flag(sensitive, WasSensitive)
    end.

embedded(node_unlock_status) ->
    case damage_node_unlock:status() of
        {ok, State} when State =:= locked; State =:= unlocked; State =:= uninitialized ->
            {ok, State};
        Other -> failure(Other)
    end;
embedded({node_unlock, Password}) ->
    case damage_node_unlock:unlock(Password) of
        ok -> ok;
        Other -> failure(Other)
    end.

bridge(Operation) ->
    case erm_user_bridge:request(Operation) of
        {ok, #{<<"state">> := <<"locked">>}} when Operation =:= node_unlock_status ->
            {ok, locked};
        {ok, #{<<"state">> := <<"uninitialized">>}} when Operation =:= node_unlock_status ->
            {ok, uninitialized};
        {ok, #{<<"state">> := <<"unlocked">>}} when Operation =:= node_unlock_status ->
            {ok, unlocked};
        {ok, #{<<"state">> := <<"unlocked">>}} -> ok;
        Other -> failure(Other)
    end.

%% Only public error categories may cross into the widget's process or diagnostics.
failure({error, uninitialized}) -> {error, not_initialized};
failure({error, R}) when R =:= password_required; R =:= invalid_password; R =:= forbidden;
                         R =:= unauthorized; R =:= busy; R =:= timeout; R =:= invalid_response ->
    {error, R};
failure({error, R}) when R =:= unsafe_credential; R =:= credential_unreadable;
                         R =:= invalid_credential -> {error, unauthorized};
failure({error, R}) when R =:= unsupported_operation; R =:= invalid_bridge_configuration;
                         R =:= unknown_bridge_server_user; R =:= untrusted_socket;
                         R =:= unsafe_socket_directory; R =:= unsafe_socket_path ->
    {error, invalid_config};
failure({error, _}) -> {error, unavailable};
failure(_) -> {error, invalid_response}.
