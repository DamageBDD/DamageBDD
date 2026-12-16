%% No real node, relay or CLN. Use actual BIP-340, NIP-04 and JSON codecs.
-module(damage_nwc_readonly_tests).
-include_lib("eunit/include/eunit.hrl").

methods_test() ->
    Expected = [<<"get_info">>, <<"get_balance">>, <<"lookup_invoice">>, <<"list_transactions">>],
    ?assertEqual(Expected, damage_nwc_listener:supported_methods()),
    ?assertEqual(Expected, damage_nwc_request_handler:supported_methods()).

json_scalars_test() ->
    Map = #{<<"error">> => null, <<"list">> => [], <<"b">> => [true, false]},
    ?assertEqual(Map, jsx:decode(damage_nostr:encode_nwc_payload(Map), [return_maps])).

readonly_test_() ->
    {timeout, 60, fun isolated/0}.

isolated() ->
    Mods = [damage_cln, damage_nwc_ledger_events, damage_nwc_session_index,
            damage_nwc_http, secrets, gun],
    Old = application:get_env(damage, nwc_l402_new_wallets),
    ?assertEqual(undefined, whereis(damage_nwc_listener)),
    ok = meck:new(Mods, [non_strict, no_link]),
    try
        Node = damage_nostr:generate_nsec(),
        ok = meck:expect(secrets, retrieve_decrypt, fun(damage_nostr_nsec) -> {ok, Node} end),
        Wallet = damage_nostr:public_key_hex(),
        {Pub, SK} = damage_nostr:nsec_to_npub(damage_nostr:generate_nsec()),
        Client = binary:encode_hex(Pub, lowercase),
        State = damage_nwc_listener:test_state(Wallet, self()),
        ok = meck:expect(gun, ws_send, fun(Pid, fixture, {text, Frame}) ->
            Pid ! {reply, Frame}, ok
        end),
        Pins = #{owner => <<"owner">>, ledger_ct => <<"dedicated">>, admin => <<"admin">>,
                 registry_ct => <<"registry">>, service_pubkey => Wallet},
        ok = application:set_env(damage, nwc_l402_new_wallets, Pins),
        Session = #{client_pubkey => Client, owner => <<"owner">>, ledger_ct => <<"dedicated">>,
                    meta => #{<<"wallet_pubkey">> => Wallet}},
        set_session(Session),
        Call = fun(M, P) -> request(M, P, Wallet, Client, SK, State) end,
        Info = Call(<<"get_info">>, #{}),
        ?assertMatch(#{<<"error">> := null}, Info),
        ?assertEqual(damage_nwc_listener:supported_methods(),
                     maps:get(<<"methods">>, maps:get(<<"result">>, Info))),
        lists:foreach(fun(Method) ->
            ?assertMatch(#{<<"error">> := #{<<"code">> := <<"RESTRICTED">>},
                           <<"result">> := null},
                         Call(Method, #{<<"invoice">> => <<"opaque">>, <<"amount">> => 10}))
        end, [<<"pay_invoice">>, <<"multi_pay_invoice">>, <<"pay_keysend">>,
              <<"multi_pay_keysend">>, <<"make_invoice">>, <<"unknown">>]),
        Balance = fun() -> Call(<<"get_balance">>, #{}) end,
        set_totals(Client, {123, 150, 27}, false),
        ?assertMatch(#{<<"error">> := null, <<"result">> := #{<<"balance">> := 123}}, Balance()),
        set_totals(Client, {0, 0, 0}, false),
        ?assertMatch(#{<<"error">> := null, <<"result">> := #{<<"balance">> := 0}}, Balance()),
        set_totals(Client, {99, 0, 0}, false),
        ?assertMatch(#{<<"result">> := null, <<"error">> := #{}}, Balance()),
        set_totals(Client, {0, 0, 0}, true),
        ?assertMatch(#{<<"result">> := null, <<"error">> := #{}}, Balance()),
        ?assertEqual([], meck:history(damage_nwc_ledger_events)),
        lists:foreach(fun(Bad) ->
            set_session(Bad),
            ?assertMatch(#{<<"error">> := #{<<"code">> := <<"UNAUTHORIZED">>}}, Balance())
        end, [Session#{owner => <<"other">>}, Session#{client_pubkey => Wallet},
              Session#{meta => #{<<"wallet_pubkey">> => Client}},
              Session#{meta => #{<<"wallet_pubkey">> => Wallet, <<"policy">> => #{<<"revoked">> => true}}}]),
        set_session(Session#{ledger_ct => <<"legacy">>, meta => #{}}),
        ok = meck:expect(damage_nwc_ledger_events, client_balance_msat,
                         fun(<<"legacy">>, C) when C =:= Client -> {ok, 42} end),
        ?assertMatch(#{<<"result">> := #{<<"balance">> := 42}}, Balance()),
        ok = meck:expect(damage_nwc_ledger_events, client_transactions,
                         fun(<<"legacy">>, C, _, 0) when C =:= Client -> {ok, []} end),
        ?assertMatch(#{<<"result">> := #{<<"transactions">> := []}},
                     Call(<<"list_transactions">>, #{})),
        ok = meck:expect(damage_nwc_ledger_events, client_transactions,
            fun(<<"legacy">>, C, 100, 0) when C =:= Client ->
                {ok, [#{kind => <<"credit">>, ref => Wallet, amount_msat => 11}]}
            end),
        Lookup = fun(H) -> Call(<<"lookup_invoice">>, #{<<"payment_hash">> => H}) end,
        ?assertMatch(#{<<"result">> := #{<<"amount">> := 11}}, Lookup(Wallet)),
        ?assertMatch(#{<<"error">> := #{<<"code">> := <<"NOT_FOUND">>}}, Lookup(Client)),
        ?assertEqual([], meck:history(damage_cln)),
        [?assert(meck:validate(M)) || M <- Mods]
    after
        meck:unload(Mods),
        case Old of
            {ok, Value} -> application:set_env(damage, nwc_l402_new_wallets, Value);
            undefined -> application:unset_env(damage, nwc_l402_new_wallets)
        end
    end.

set_session(Session = #{client_pubkey := _}) ->
    ok = meck:expect(damage_nwc_session_index, get, fun(_) -> {ok, Session} end).

set_totals(Client, Totals, Revoked) ->
    Args = [binary_to_list(Client)],
    ok = meck:expect(damage_nwc_http, ledger_call_user_dry,
        fun(<<"admin">>, <<"dedicated">>, Method, A) when A =:= Args ->
            Value = case Method of
                "policy_of" -> {Revoked, 10, 100, 0, 0};
                "client_totals" -> Totals
            end,
            #{"return_type" => "ok", "return_value" => Value}
        end).

request(Method, Params, Wallet, Client, SK, State) ->
    Plain = jsx:encode(#{<<"method">> => Method, <<"params">> => Params,
                         <<"client_pubkey">> => Wallet}),
    {ok, Cipher, Iv} = damage_nostr:nip04_encrypt(Plain, SK, Wallet),
    Event0 = damage_nostr:construct_event(Client, 23194, <<Cipher/binary, "?iv=", Iv/binary>>,
                                         erlang:system_time(second), [[<<"p">>, Wallet]]),
    Event = damage_nostr:finalize_event(Event0, SK),
    Id = maps:get(<<"id">>, Event),
    Frame = fun(E) -> jsx:encode([<<"EVENT">>, <<"relay">>, E]) end,
    ?assertEqual(State, damage_nwc_listener:handle_ws_message(
        Frame(Event#{<<"content">> => <<"changed">>}), State)),
    %% The second subscription must not invoke a second handler or send a second reply.
    Next = damage_nwc_listener:handle_ws_message(Frame(Event), State),
    ?assertNotEqual(State, Next),
    ?assertEqual({noreply, Next}, damage_nwc_listener:handle_cast({wallet_request, Event}, Next)),
    Reply = receive {reply, Msg} -> Msg after 1000 -> error(no_reply) end,
    receive {reply, _} -> error(duplicate_reply) after 0 -> ok end,
    [<<"EVENT">>, Response] = jsx:decode(Reply, [return_maps]),
    {ok, #{pubkey := Wallet, kind := 23195, content := Body, tags := Tags}} =
        damage_nostr_event:verify(Response),
    ?assert(lists:member([<<"e">>, Id], Tags)),
    ?assert(lists:member([<<"p">>, Client], Tags)),
    {ok, Decrypted} = damage_nostr:nip04_decrypt_content(Body, SK, Wallet),
    #{<<"result_type">> := Method} = jsx:decode(Decrypted, [return_maps]).
