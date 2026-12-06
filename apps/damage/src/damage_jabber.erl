%% Copyright 2026 DamageBDD contributors. Licensed under Apache-2.0.
%% Configuration and integration boundary. No request can select a backend or host.
-module(damage_jabber).
-compile({no_auto_import, [now/0]}).
-export([config/0, get/2, enabled/0, child_specs/0, ensure_started/0,
         now/0, id/0, bin/1, need/1, fail/1, owner/1, localpart/1,
         allowed/2, fresh/1, account/1, public_account/1, call/3,
         validate_config/1, seal_key/0]).

config() -> application:get_env(damage, jabber_bridge, #{}).
get(Key, Default) -> maps:get(Key, config(), Default).
enabled() -> get(enabled, false) =:= true.
now() -> erlang:system_time(second).
id() -> string:lowercase(binary:encode_hex(crypto:strong_rand_bytes(16))).
bin(B) when is_binary(B) -> B;
bin(L) when is_list(L) -> unicode:characters_to_binary(L).
need({ok, V}) -> V;
need(ok) -> ok;
need({error, Code}) -> fail(Code).
fail(Code) -> throw({bridge_error, Code}).

child_specs() ->
    case enabled() of
        false -> [];
        true -> [#{id => damage_jabber_sup,
                   start => {damage_jabber_sup, start_link, []},
                   restart => permanent, shutdown => infinity,
                   type => supervisor, modules => [damage_jabber_sup]}]
    end.

%% Normal startup is wired into damage_sup by tools/integrate.py.
%% This recovery hook never creates an unsupervised worker.
ensure_started() ->
    case {enabled(), whereis(damage_jabber_sup)} of
        {false, _} -> {error, disabled};
        {true, Pid} when is_pid(Pid) -> ok;
        {true, undefined} ->
            Parent = get(parent_supervisor, damage_sup),
            case whereis(Parent) of
                undefined -> {error, supervisor_unavailable};
                _ ->
                    case supervisor:start_child(Parent, hd(child_specs())) of
                        {ok, _} -> ok;
                        {error, {already_started, _}} -> ok;
                        _ -> {error, supervisor_unavailable}
                    end
            end
    end.

validate_config(C) ->
    try
        true = maps:get(single_writer, C, false),
        true = maps:get(writer_node, C) =:= node(),
        <<"ct_", _/binary>> = maps:get(registry_contract, C),
        Network = maps:get(network_id, C),
        true = is_binary(Network) andalso byte_size(Network) > 0,
        Domain = maps:get(domain, C),
        match = re:run(Domain, <<"^[a-z0-9][a-z0-9.-]*[a-z0-9]$">>, [{capture, none}]),
        true = maps:get(confirmations, C, 3) >= 1,
        true = maps:get(freshness_seconds, C, 120) >= 10,
        true = maps:get(session_ttl, C, 300) >= 30,
        true = maps:get(session_ttl, C, 300) =< 900,
        #{scheme := <<"https">>, host := _} = uri_string:parse(maps:get(public_origin, C)),
        Path = maps:get(data_file, C),
        absolute = filename:pathtype(Path),
        ok
    catch _:_ -> {error, invalid_config}
    end.

seal_key() ->
    SecretName = get(store_key_secret, damage_jabber_store_key),
    case secrets:retrieve_decrypt(SecretName) of
        {ok, Key} when is_binary(Key), byte_size(Key) =:= 32 -> Key;
        {ok, Encoded} ->
            try base64:decode(bin(Encoded)) of
                Key when byte_size(Key) =:= 32 -> Key;
                _ -> fail(store_key_unavailable)
            catch _:_ -> fail(store_key_unavailable)
            end;
        _ -> fail(store_key_unavailable)
    end.

owner(<<"ak_", Rest/binary>> = Owner) when byte_size(Rest) >= 32,
                                               byte_size(Rest) =< 64 -> Owner;
owner(_) -> fail(unauthorized).

localpart(Name) when is_binary(Name) ->
    Reserved = [<<"admin">>, <<"administrator">>, <<"root">>, <<"system">>,
                <<"support">>, <<"ecai">>, <<"damagebdd">>, <<"postmaster">>],
    case re:run(Name, <<"^[a-z0-9][a-z0-9._-]{2,31}$">>, [{capture, none}]) of
        match ->
            case lists:member(Name, Reserved) of
                false -> Name;
                true -> fail(reserved_localpart)
            end;
        nomatch -> fail(invalid_localpart)
    end;
localpart(_) -> fail(invalid_localpart).

fresh(#{checked_at := T}) ->
    Age = now() - T,
    T > 0 andalso Age >= 0 andalso Age =< get(freshness_seconds, 120);
fresh(_) -> false.

allowed(#{revoked := false, owner_enabled := true, operator_blocked := false,
          capabilities := Caps}, Capability) ->
    Bit = case Capability of xmpp -> 1; knowledge -> 2; chat -> 4 end,
    (Caps band Bit) =:= Bit;
allowed(_, _) -> false.

account(Owner) ->
    need(damage_jabber_store:read(fun(S) ->
        case maps:find(Owner, maps:get(accounts, S, #{})) of
            {ok, A} -> {ok, A#{chain_fresh => fresh(maps:get(snapshot, S, #{}))}};
            error -> {error, not_found}
        end
    end)).

public_account(A) ->
    D = maps:get(desired, A),
    Fresh = maps:get(chain_fresh, A, false),
    Synced = maps:get(sync_status, A, <<"pending">>),
    D#{jid => <<(maps:get(localpart, D))/binary, "@", (get(domain, <<>>))/binary>>,
       lifecycle => case maps:get(revoked, D) of true -> <<"revoked">>; false -> <<"active">> end,
       chain_status => case Fresh of true -> <<"confirmed">>; false -> <<"stale">> end,
       sync_status => Synced,
       usable => Fresh andalso Synced =:= <<"ready">> andalso allowed(D, xmpp)}.

%% Only deployment-configured module atoms reach apply/3. No JSON-to-atom conversion.
call(Module, Function, Args) ->
    try apply(Module, Function, Args) of
        {error, _} = Error -> Error;
        Result -> Result
    catch
        throw:{bridge_error, Code} -> {error, Code};
        _:_ -> {error, backend_unavailable}
    end.
