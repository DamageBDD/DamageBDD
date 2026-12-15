%% Operator-owned scope. No feature/context option may weaken these checks.
-module(damage_tls_scope).
-license("Apache-2.0").
-include_lib("kernel/include/file.hrl").
-export([validate_settings/1, prepare/2, parse_target/1, public_address/1, resolve/1,
         validate_addresses/1, proxy_allowed/1]).

%% Operator configuration is a proper list of {atom(), Value} pairs, never a
%% map (including nested values). Reject duplicates rather than depend on
%% first/last-wins semantics for an authorization or safety setting.
-spec validate_settings(term()) -> ok | {error, term()}.
validate_settings(Settings) ->
    try
        validate_entries(Settings, []),
        require(is_boolean(proplists:get_value(enabled, Settings, false)),
                {invalid_switch, enabled}),
        ok
    catch
        throw:Why -> {error, Why}
    end.

validate_entries([], _Seen) -> ok;
validate_entries([{Key, Value} | Rest], Seen) when is_atom(Key) ->
    require(not lists:member(Key, Seen), {duplicate_tls_posture_setting, Key}),
    require(not contains_map(Value), {tls_posture_configuration_contains_map, Key}),
    validate_entries(Rest, [Key | Seen]);
validate_entries(_, _) -> throw(tls_posture_configuration_must_be_proplist).

contains_map(Value) when is_map(Value) -> true;
contains_map([Head | Tail]) -> contains_map(Head) orelse contains_map(Tail);
contains_map(Value) when is_tuple(Value) -> contains_map(tuple_to_list(Value));
contains_map(_) -> false.

-spec prepare(binary() | string(), proplists:proplist()) ->
    {ok, map(), proplists:proplist()} | {error, term()}.
prepare(Value, Settings) ->
    try
        case validate_settings(Settings) of
            ok -> ok;
            {error, Why} -> throw(Why)
        end,
        require(proplists:get_value(enabled, Settings, false), tls_posture_disabled),
        native = proplists:get_value(backend, Settings, native),
        {ok, Target} = parse_target(Value),
        Allowed = proplists:get_value(allowed_origins, Settings, []),
        require(is_list(Allowed) andalso length(Allowed) >= 1 andalso
                length(Allowed) =< 1000, operator_allowlist_required),
        Origins = [begin {ok, T} = parse_target(A), maps:get(origin, T) end || A <- Allowed],
        require(lists:member(maps:get(origin, Target), Origins), origin_not_authorized),
        Ref = text(proplists:get_value(authorization_ref, Settings, <<>>)),
        require(byte_size(Ref) > 0 andalso byte_size(Ref) =< 512 andalso
                string:trim(Ref) =/= <<>>, authorization_reference_required),
        %% Retain only named operator settings. No arbitrary ssl_opts or injected
        %% resolver/transport functions are accepted by the production API.
        S0 = [{K, V} || {K, V} <- Settings, lists:member(K, [lock_dir, ca_file])],
        S1 = lists:foldl(fun({K, Default, Min, Max}, Acc) ->
            V = proplists:get_value(K, Settings, Default),
            require(is_integer(V) andalso V >= Min andalso V =< Max, {invalid_limit, K}),
            [{K, V} | Acc]
        end, S0, [{handshake_timeout_seconds, 8, 1, 10},
                   {cooldown_seconds, 600, 300, 86400},
                   {expiry_warning_days, 14, 0, 90}]),
        S2 = lists:foldl(fun({K, Default}, Acc) ->
            V = proplists:get_value(K, Settings, Default),
            require(is_boolean(V), {invalid_switch, K}),
            [{K, V} | Acc]
        end, S1, [{probe_hybrid, true}, {check_legacy, false},
                   {require_ocsp_staple, false}]),
        Dir = path(proplists:get_value(lock_dir, S2, <<>>)),
        case proplists:lookup(ca_file, S2) of
            {ca_file, CA0} ->
                CA = path(CA0),
                require(filelib:is_regular(CA), invalid_operator_ca_file);
            none -> ok
        end,
        ok = proxy_allowed(maps:get(host, Target)),
        SafeSettings = lists:keystore(lock_dir, 1, S2, {lock_dir, Dir}),
        {ok, Target, [{authorization_ref, Ref} | SafeSettings]}
    catch
        throw:Reason -> {error, Reason};
        _:_ -> {error, invalid_tls_operator_configuration}
    end.

-spec parse_target(binary() | string()) -> {ok, map()} | {error, term()}.
parse_target(Value) ->
    try
        Bin = text(Value),
        require(byte_size(Bin) >= 1 andalso byte_size(Bin) =< 512, invalid_target),
        require(lists:all(fun(C) -> C >= 33 andalso C < 127 andalso C =/= $\\ end,
                          binary_to_list(Bin)), invalid_target_characters),
        U = uri_string:parse(Bin),
        require(is_map(U), invalid_target),
        require(string:lowercase(maps:get(scheme, U, <<>>)) =:= <<"https">>, https_origin_only),
        require(not lists:any(fun(K) -> maps:is_key(K, U) end,
                              [userinfo, query, fragment]), https_origin_only),
        require(lists:member(maps:get(path, U, <<>>), [<<>>, <<"/">>]), https_origin_only),
        Port = maps:get(port, U, 443),
        require(is_integer(Port) andalso Port > 0 andalso Port =< 65535, invalid_port),
        Host0 = string:lowercase(maps:get(host, U, <<>>)),
        require(byte_size(Host0) > 0 andalso byte_size(Host0) =< 253, invalid_host),
        require(binary:last(Host0) =/= $. andalso binary:match(Host0, <<"%">>) =:= nomatch,
                ambiguous_host),
        {Host, IP} = normalize_host(Host0),
        RenderHost = case IP of
            T when is_tuple(T), tuple_size(T) =:= 8 -> <<"[", Host/binary, "]">>;
            _ -> Host
        end,
        Suffix = case Port of 443 -> <<>>; _ -> <<":", (integer_to_binary(Port))/binary>> end,
        {ok, #{host => Host, port => Port, ip => IP,
               origin => <<"https://", RenderHost/binary, Suffix/binary>>}}
    catch
        throw:Why -> {error, Why};
        _:_ -> {error, invalid_target}
    end.

normalize_host(Host) ->
    case inet:parse_strict_address(binary_to_list(Host)) of
        {ok, IP} ->
            Canonical = list_to_binary(inet:ntoa(IP)),
            case tuple_size(IP) of
                4 -> require(Host =:= Canonical, ambiguous_numeric_host);
                8 -> ok
            end,
            {Canonical, IP};
        {error, _} ->
            Labels = binary:split(Host, <<".">>, [global]),
            require(lists:all(fun(L) ->
                re:run(L, <<"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$">>,
                       [{capture, none}]) =:= match
            end, Labels), invalid_dns_name),
            require(not lists:all(fun(L) ->
                re:run(L, <<"^(?:[0-9]+|0x[0-9a-f]+)$">>, [{capture, none}]) =:= match
            end, Labels), ambiguous_numeric_host),
            %% ASCII A-labels are accepted; no implicit IDNA conversion.
            {Host, undefined}
    end.

%% Fail closed for *any* configured proxy. Do not reuse damage_gun's substring
%% bypass matching and accidentally bypass a proxy-required deployment.
-spec proxy_allowed(binary()) -> ok | no_return().
proxy_allowed(_Host) ->
    case application:get_env(damage, proxy, none) of
        none -> ok;
        false -> ok;
        undefined -> ok;
        _ -> throw(tls_proxy_transport_not_supported)
    end.

%% One bounded resolution of each address family. The linked resolver dies if
%% the assessment is cancelled. No address retries or re-resolution at connect.
-spec resolve(map()) -> {ok, inet:ip_address(), [inet:ip_address()]} | {error, term()}.
resolve(#{ip := IP}) when is_tuple(IP) -> validate_addresses([IP]);
resolve(#{host := Host}) ->
    Parent = self(), Ref = make_ref(),
    {Pid, Mon} = spawn_opt(fun() ->
        Result = try
            A = resolve_family(binary_to_list(Host), inet),
            AAAA = resolve_family(binary_to_list(Host), inet6),
            validate_addresses(A ++ AAAA)
        catch _:_ -> {error, dns_resolution_failed} end,
        Parent ! {Ref, Result}
    end, [link, monitor]),
    receive
        {Ref, Result} ->
            unlink(Pid), erlang:demonitor(Mon, [flush]), Result;
        {'DOWN', Mon, process, Pid, _} -> {error, dns_resolution_failed}
    after 5000 ->
        unlink(Pid), exit(Pid, kill),
        receive {'DOWN', Mon, process, Pid, _} -> ok end,
        receive {Ref, _} -> ok after 0 -> ok end,
        {error, dns_timeout}
    end.

resolve_family(Host, Family) ->
    case inet:getaddrs(Host, Family) of
        {ok, Addresses} -> Addresses;
        {error, nxdomain} -> [];
        {error, eafnosupport} -> [];
        _ -> throw(dns_resolution_failed)
    end.

-spec validate_addresses(list()) -> {ok, inet:ip_address(), list()} | {error, atom()}.
validate_addresses(Addresses) when is_list(Addresses), length(Addresses) =< 64 ->
    Unique = lists:usort(Addresses),
    case Unique =/= [] andalso length(Unique) =< 32 andalso
         lists:all(fun public_address/1, Unique) of
        true ->
            %% Erlang tuple ordering puts IPv4 (arity 4) before IPv6 (arity 8).
            {ok, hd(Unique), Unique};
        false -> {error, non_public_or_excessive_dns_answers}
    end;
validate_addresses(_) -> {error, non_public_or_excessive_dns_answers}.

-spec public_address(term()) -> boolean().
public_address(IP) when is_tuple(IP), tuple_size(IP) =:= 4 ->
    case words_valid(tuple_to_list(IP), 255) of
        false -> false;
        true ->
            N = ip_number(IP, 8),
            not lists:any(fun({Base, Prefix}) -> in_prefix(N, Base, Prefix, 32) end,
                [{16#00000000, 8}, {16#0A000000, 8}, {16#64400000, 10},
                 {16#7F000000, 8}, {16#A9FE0000, 16}, {16#AC100000, 12},
                 {16#C0000000, 24}, {16#C0000200, 24}, {16#C0586300, 24},
                 {16#C0A80000, 16}, {16#C6120000, 15}, {16#C6336400, 24},
                 {16#CB007100, 24}, {16#E0000000, 3}])
    end;
public_address(IP) when is_tuple(IP), tuple_size(IP) =:= 8 ->
    case words_valid(tuple_to_list(IP), 65535) of
        false -> false;
        true ->
            N = ip_number(IP, 16),
            in_prefix(N, 16#20000000000000000000000000000000, 3, 128) andalso
            not lists:any(fun({Base, Prefix}) -> in_prefix(N, Base, Prefix, 128) end,
                [{16#20010000000000000000000000000000, 23},
                 {16#20010DB8000000000000000000000000, 32},
                 {16#20020000000000000000000000000000, 16},
                 {16#3FFF0000000000000000000000000000, 20}])
    end;
public_address(_) -> false.

words_valid(Ws, Max) -> lists:all(fun(W) -> is_integer(W) andalso W >= 0 andalso W =< Max end, Ws).
ip_number(IP, Bits) -> lists:foldl(fun(W, Acc) -> (Acc bsl Bits) bor W end, 0, tuple_to_list(IP)).
in_prefix(N, Base, Prefix, Width) -> (N bsr (Width - Prefix)) =:= (Base bsr (Width - Prefix)).
require(true, _) -> ok;
require(false, Why) -> throw(Why).
text(B) when is_binary(B) -> B;
text(L) when is_list(L) -> unicode:characters_to_binary(L).
path(V) ->
    P = binary_to_list(text(V)),
    require(filename:pathtype(P) =:= absolute andalso not lists:member(0, P), absolute_operator_path_required),
    require(not lists:member("..", filename:split(P)), parent_path_not_allowed),
    P.
