%% A phone session is the original authenticated AF_UNIX connection. Nothing
%% here issues an HTTP token or accepts a client-supplied address or role.
-module(damage_phone_dashboard).
-export([owner/0, login/3, serve/3]).
-define(LIFETIME_MS, 900000).

%% Only called after both the kernel peer check and a fresh password unlock.
%% An explicitly configured, independent administrator is never impersonated.
owner() ->
    case admin() of
        {ok, Address} -> {dashboard, {admin, Address}};
        _ -> success(#{state => unlocked})
    end.

admin() ->
    try
        {ok, unlocked} = damage_node_unlock:status(),
        {ok, Address} = secrets:node_wallet_address(),
        [Address] = application:get_env(damage, node_admins, []),
        true = damage_browser_auth:valid_address(Address),
        true = damage_auth:is_node_admin_account(Address),
        {ok, Address}
    catch _:_ -> denied
    end.

%% Use the same throttling service and credential check as ordinary Damage
%% sign-in. Neither a managed credential nor a role query can open admin mode.
login(Uid, Email, Password) ->
    try
        {ok, unlocked} = damage_node_unlock:status(),
        case damage_browser_auth:attempt({phone, Uid}) of
            ok ->
                case damage_accounts:check_credentials(string:trim(Email), Password) of
                    {ok, Address, _} when is_binary(Address) ->
                        true = damage_browser_auth:valid_address(Address),
                        {dashboard, {user, Address}};
                    _ -> error_reply(invalid_password)
                end;
            {error, rate_limited} -> error_reply(rate_limited);
            _ -> error_reply(unavailable)
        end
    catch _:_ -> error_reply(unavailable)
    end.

serve(Socket, Principal, PeerValid) ->
    %% Tail call out of the authentication frame before waiting for input.
    Deadline = erlang:monotonic_time(millisecond) + ?LIFETIME_MS,
    respond(Socket, Principal, PeerValid, Deadline, false).

authorized({admin, Address}) -> admin() =:= {ok, Address};
authorized({user, _}) -> damage_node_unlock:status() =:= {ok, unlocked}.

respond(Socket, Principal, PeerValid, Deadline, Refresh) ->
    true = PeerValid() andalso authorized(Principal),
    Reply = snapshot(Principal, Refresh),
    %% A slow balance source must not extend a grant past its deadline.
    true = (not Refresh orelse (PeerValid() andalso authorized(Principal))),
    Remaining = Deadline - erlang:monotonic_time(millisecond),
    true = Remaining > 0,
    ok = gen_tcp:send(Socket, jsx:encode(success(Reply))),
    case gen_tcp:recv(Socket, 0, Remaining) of
        {ok, Frame} when byte_size(Frame) =< 128 ->
            case jsx:decode(Frame, [return_maps]) of
                #{<<"v">> := 1, <<"op">> := <<"refresh">>} = R when map_size(R) =:= 2 ->
                    respond(Socket, Principal, PeerValid, Deadline, true);
                _ -> ok
            end;
        _ -> ok
    end.

snapshot({Role, Address}, Refresh) ->
    {D, A, S} = case Refresh of
        true -> balances(Address);
        false -> {<<"Tap refresh">>, <<"Tap refresh">>, <<"Tap refresh">>}
    end,
    Base = #{role => Role, address => Address, damage => D, ae => A, sats => S},
    case Role of
        user -> Base;
        admin ->
            Apps = application:which_applications(),
            Base#{node => #{damage => service(damage, Apps), ecai => service(ecai, Apps),
                uptime_s => element(1, erlang:statistics(wall_clock)) div 1000,
                memory_mb => erlang:memory(total) div 1048576,
                processes => erlang:system_info(process_count)}}
    end.

service(Name, Apps) ->
    case lists:keymember(Name, 1, Apps) of true -> <<"Running">>; false -> <<"Stopped">> end.

balances(Address) ->
    try damage_accounts:wallet_snapshot(Address) of
        #{address := Address, balances := Assets, stale := false} ->
            {amount(damage, Assets), amount(ae, Assets), amount(lightning, Assets)};
        _ -> unavailable()
    catch _:_ -> unavailable()
    end.

unavailable() -> {<<"Unavailable">>, <<"Unavailable">>, <<"Unavailable">>}.

%% Keep base units exact even above 2^53. Only fixed-point text crosses IPC.
amount(Key, Assets) ->
    case maps:get(Key, Assets, undefined) of
        #{available := true, amount := Digits, decimals := Places}
                when is_binary(Digits), byte_size(Digits) =< 96,
                     is_integer(Places), Places > 0, Places =< 32 ->
            Pad = max(0, Places + 1 - byte_size(Digits)),
            Size = Pad + byte_size(Digits) - Places,
            <<Whole:Size/binary, Fraction/binary>> = <<(binary:copy(<<"0">>, Pad))/binary, Digits/binary>>,
            case string:trim(Fraction, trailing, "0") of
                <<>> -> Whole;
                Part -> <<Whole/binary, ".", Part/binary>>
            end;
        _ -> <<"Unavailable">>
    end.

success(Value) -> #{v => 1, ok => true, result => Value}.
error_reply(Code) -> #{v => 1, ok => false, error => Code}.
