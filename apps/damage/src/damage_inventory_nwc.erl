%% Native NIP-47 client, using the project's gun/nostrlib_schnorr and OTP crypto.
%% Exact relay allowlist, authenticated replies and no payment retries.
-module(damage_inventory_nwc).
-license("Apache-2.0").
-export([connection/2,info/2,balance/2,pay/3,lookup/3,verify_payment/2,
         sign_event/4,verify_event/1,validate_info/2]).
-import(damage_inventory_util,[need/2,g/2,g/3,text/2,hex/1,unhex/1,uint/1,id/0]).

connection(URI,Allowed) ->
    _ = text(URI,4096), U = uri_string:parse(URI),
    need(is_map(U),invalid_nwc_uri), PubHex = g(host,U),
    need(g(scheme,U) =:= <<"nostr+walletconnect">> andalso
         g(userinfo,U) =:= undefined andalso g(port,U) =:= undefined andalso
         g(fragment,U) =:= undefined andalso lists:member(g(path,U,<<>>),[<<>>,<<"/">>]),invalid_nwc_uri),
    Pub = hex32(PubHex), Params = uri_string:dissect_query(g(query,U,<<>>)),
    Secrets = [V || {<<"secret">>,V} <- Params], Relays = [V || {<<"relay">>,V} <- Params],
    need(length(Secrets) =:= 1 andalso length(Relays) =:= 1,invalid_nwc_uri),
    Secret = hex32(hd(Secrets)), Relay = hd(Relays),
    need(lists:member(Relay,Allowed),nwc_relay_not_allowed),
    R = uri_string:parse(Relay),
    need(g(scheme,R) =:= <<"wss">> andalso g(userinfo,R) =:= undefined andalso
         g(fragment,R) =:= undefined andalso g(host,R) =/= undefined,invalid_nwc_relay),
    %% Validate scalar and public point through OpenSSL before retaining the URI.
    _ = damage_inventory_cipher:shared(Secret,Pub),
    #{pubkey => PubHex,public => Pub,secret => Secret,relay => Relay,
      wallet_id => damage_inventory_util:hash(<<PubHex/binary,":",(hd(Secrets))/binary>>)}.
hex32(B) ->
    need(is_binary(B) andalso byte_size(B) =:= 64,invalid_nwc_key),
    need(re:run(B,<<"^[0-9a-f]{64}$">>,[{capture,none}]) =:= match,invalid_nwc_key), unhex(B).

info(URI,Allowed) ->
    validate_info(call(URI,Allowed,<<"get_info">>,#{}),URI).
validate_info(R,URI) ->
    need(mainnet_network(g(network,R),URI) andalso is_list(g(methods,R)),nwc_mainnet_required),
    Methods = g(methods,R),
    need(lists:all(fun(M)->lists:member(M,Methods) end,
        [<<"get_balance">>,<<"pay_invoice">>,<<"lookup_invoice">>]),nwc_capabilities_missing),
    #{network => <<"mainnet">>, methods => Methods}.
%% The supplied older DamageBDD wallet advertises "bitcoin", not the NIP-47
%% network name. Accept that alias ONLY for operator-pinned, verified-mainnet wallets.
mainnet_network(<<"mainnet">>,_) -> true;
mainnet_network(<<"bitcoin">>,URI) ->
    U = uri_string:parse(URI),
    lists:member(g(host,U),application:get_env(damage,inventory_nwc_legacy_mainnet_pubkeys,[]));
mainnet_network(_,_) -> false.
balance(URI,Allowed) -> integer_to_binary(uint(g(balance,call(URI,Allowed,<<"get_balance">>,#{})))).
pay(URI,Allowed,Invoice) -> call(URI,Allowed,<<"pay_invoice">>,#{invoice => Invoice}).
lookup(URI,Allowed,Hash) -> call(URI,Allowed,<<"lookup_invoice">>,#{payment_hash => Hash}).
verify_payment(Result,Expected) ->
    Pre = unhex(g(preimage,Result)), need(byte_size(Pre) =:= 32,invalid_payment_proof),
    H = hex(crypto:hash(sha256,Pre)), need(H =:= Expected,invalid_payment_proof),
    %% fees_paid is optional in NIP-47. Missing fees remain unknown; never invent 0.
    Fees = uint(g(fees_paid,Result)),
    #{payment_hash => H,fees_paid_msat => integer_to_binary(Fees)}.

call(URI,Allowed,Method,Params) ->
    C = connection(URI,Allowed),
    {module,nostrlib_schnorr} = code:ensure_loaded(nostrlib_schnorr),
    need(erlang:function_exported(nostrlib_schnorr,sign,3) andalso
         erlang:function_exported(nostrlib_schnorr,verify,3),nwc_signer_unavailable),
    U = uri_string:parse(maps:get(relay,C)), Host = binary_to_list(g(host,U)),
    Path0 = case g(path,U,<<"/">>) of <<>> -> <<"/">>; P -> P end,
    Path = case g(query,U) of undefined -> Path0; Q -> <<Path0/binary,"?",Q/binary>> end,
    Opts = #{transport => tls,tls_opts => damage_gun:tls_opts(Host),connect_timeout => 5000},
    Deadline = erlang:monotonic_time(millisecond)+25000,
    case damage_gun:open_ws(Host,g(port,U,443),Path,Opts) of
        {ok,Conn,Stream} ->
            try exchange(Conn,Stream,C,Method,Params,Deadline)
            after damage_gun:ws_close(Conn), flush(Conn,Stream) end;
        _ -> need(false,nwc_connection_failed)
    end.
exchange(Conn,Stream,C,Method,Params,Deadline) ->
    Wallet = maps:get(pubkey,C), InfoSub = id(),
    send(Conn,Stream,[<<"REQ">>,InfoSub,#{authors => [Wallet],kinds => [13194],limit => 1}]),
    Info = wait_info(Conn,Stream,InfoSub,Wallet,Deadline,null),
    send(Conn,Stream,[<<"CLOSE">>,InfoSub]),
    Methods = binary:split(g(content,Info),<<" ">>,[global]),
    need(lists:member(Method,Methods),nwc_method_not_advertised),
    Mode = encryption(g(tags,Info)), Secret = maps:get(secret,C), Pub = maps:get(public,C),
    Content = damage_inventory_cipher:encrypt(Mode,Secret,Pub,jsx:encode(#{method => Method,params => Params})),
    ModeTags = case Mode of nip44 -> [[<<"encryption">>,<<"nip44_v2">>]]; nip04 -> [] end,
    Tags = [[<<"p">>,Wallet],[<<"expiration">>,integer_to_binary(erlang:system_time(second)+60)]]++ModeTags,
    Event = sign_event(Secret,23194,Tags,Content), Sub = id(), RequestId = g(id,Event), Client = g(pubkey,Event),
    send(Conn,Stream,[<<"REQ">>,Sub,#{authors => [Wallet],kinds => [23195],
                                   <<"#e">> => [RequestId],<<"#p">> => [Client],limit => 1}]),
    send(Conn,Stream,[<<"EVENT">>,Event]),
    Reply = wait_reply(Conn,Stream,Sub,Wallet,Client,RequestId,g(created_at,Event),Deadline),
    need(reply_mode(g(tags,Reply)) =:= Mode,nwc_encryption_mismatch),
    Plain = damage_inventory_cipher:decrypt(Mode,Secret,Pub,g(content,Reply)),
    R = jsx:decode(Plain,[return_maps]), need(g(result_type,R) =:= Method,nwc_result_type_mismatch),
    need(g(error,R,null) =:= null,nwc_wallet_rejected),
    Value = g(result,R), need(is_map(Value),invalid_nwc_result), Value.
send(C,S,Value) ->
    case damage_gun:ws_send(C,S,{text,jsx:encode(Value)}) of
        {'EXIT',_} -> need(false,nwc_transport_error);
        {error,_} -> need(false,nwc_transport_error);
        _ -> ok
    end.
recv(C,S,Deadline) ->
    Timeout = erlang:max(0,Deadline-erlang:monotonic_time(millisecond)),
    receive
        {gun_ws,C,S,{text,Data}} when byte_size(Data) =< 131072 ->
            try jsx:decode(Data,[return_maps]) catch _:_ -> need(false,invalid_relay_json) end;
        {gun_ws,C,S,{ping,Data}} -> _ = damage_gun:ws_send(C,S,{pong,Data}), recv(C,S,Deadline);
        {gun_ws,C,S,_} -> need(false,nwc_connection_closed);
        {gun_down,C,_,_,_} -> need(false,nwc_connection_closed);
        {gun_error,C,S,_} -> need(false,nwc_transport_error)
    after Timeout -> need(false,nwc_timeout)
    end.
wait_info(C,S,Sub,Wallet,D,Best) ->
    case recv(C,S,D) of
        [<<"EVENT">>,Sub,E] when is_map(E) ->
            Valid = verify_event(E) andalso g(pubkey,E) =:= Wallet andalso g(kind,E) =:= 13194,
            Next = case Valid andalso (Best =:= null orelse g(created_at,E) > g(created_at,Best)) of
                true -> E; false -> Best end,
            wait_info(C,S,Sub,Wallet,D,Next);
        [<<"EOSE">>,Sub] -> need(Best =/= null,nwc_info_missing), Best;
        [<<"CLOSED">>,Sub|_] -> need(false,nwc_subscription_closed);
        _ -> wait_info(C,S,Sub,Wallet,D,Best)
    end.
wait_reply(C,S,Sub,Wallet,Client,Request,Started,D) ->
    case recv(C,S,D) of
        [<<"EVENT">>,Sub,E] when is_map(E) ->
            Valid = verify_event(E) andalso g(pubkey,E) =:= Wallet andalso g(kind,E) =:= 23195
                andalso g(created_at,E) >= Started-60 andalso
                tag_values(<<"e">>,g(tags,E)) =:= [Request] andalso tag_values(<<"p">>,g(tags,E)) =:= [Client],
            case Valid of true -> E; false -> wait_reply(C,S,Sub,Wallet,Client,Request,Started,D) end;
        [<<"CLOSED">>,Sub|_] -> need(false,nwc_subscription_closed);
        _ -> wait_reply(C,S,Sub,Wallet,Client,Request,Started,D)
    end.
tag_values(Name,Tags) -> [V || [N,V|_] <- Tags,N =:= Name].
encryption(Tags) ->
    case tag_values(<<"encryption">>,Tags) of
        [] -> nip04;
        [Modes] ->
            List = binary:split(Modes,<<" ">>,[global]),
            case lists:member(<<"nip44_v2">>,List) of
                true -> nip44;
                false -> need(lists:member(<<"nip04">>,List),unsupported_nwc_encryption),nip04
            end;
        _ -> need(false,invalid_nwc_encryption)
    end.
reply_mode(Tags) ->
    case tag_values(<<"encryption">>,Tags) of
        [] -> nip04; [<<"nip04">>] -> nip04; [<<"nip44_v2">>] -> nip44;
        _ -> need(false,invalid_nwc_encryption)
    end.
sign_event(SK,Kind,Tags,Content) ->
    {ok,PK} = nostrlib_schnorr:new_publickey(SK),
    E0 = #{pubkey => hex(PK),created_at => erlang:system_time(second),kind => Kind,tags => Tags,content => Content},
    Hash = event_hash(E0),
    {ok,Sig} = nostrlib_schnorr:sign(Hash,SK,crypto:strong_rand_bytes(32)),
    need(nostrlib_schnorr:verify(Hash,PK,Sig) =:= true,nwc_signer_selfcheck_failed),
    E0#{id => hex(Hash),sig => hex(Sig)}.
verify_event(E) ->
    try
        T = g(created_at,E), K = g(kind,E), Tags = g(tags,E),
        need(is_integer(T) andalso T >= 0 andalso T =< erlang:system_time(second)+60,invalid_event_time),
        need(is_integer(K) andalso is_list(Tags) andalso length(Tags) =< 100,invalid_event),
        need(lists:all(fun(Tag)-> is_list(Tag) andalso lists:all(fun erlang:is_binary/1,Tag) end,Tags),invalid_event),
        Content = g(content,E), need(is_binary(Content) andalso byte_size(Content) =< 100000,invalid_event),
        H = event_hash(E), need(hex(H) =:= g(id,E),invalid_event_id),
        Sig = unhex(g(sig,E)),need(byte_size(Sig) =:= 64,invalid_event_signature),
        nostrlib_schnorr:verify(H,hex32(g(pubkey,E)),Sig) =:= true
    catch _:_ -> false end.
event_hash(E) -> crypto:hash(sha256,jsx:encode([0,g(pubkey,E),g(created_at,E),g(kind,E),g(tags,E),g(content,E)])).
flush(C,S) ->
    receive
        {gun_ws,C,S,_} -> flush(C,S);
        {gun_down,C,_,_,_} -> flush(C,S);
        {gun_error,C,S,_} -> flush(C,S)
    after 0 -> ok end.
