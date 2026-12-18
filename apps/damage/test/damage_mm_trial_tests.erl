%% Apache-2.0. No network, production secrets, live worker, or shared journal.
-module(damage_mm_trial_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1,mul/2]).
-define(A,damage_mm_fake_exchange).
-define(S,<<"DAMAGEUSDT">>).

market(Bid,Ask) ->
    M=?A:fixture_market(),
    M#{bid=>dec(Bid),ask=>dec(Ask),bids=>[{dec(Bid),dec(10000)}],
       asks=>[{dec(Ask),dec(10000)}],rules=>(maps:get(rules,M))#{fee=>dec("0.002")}}.

fixture(F) ->
    Suffix=binary_to_list(damage_mm_math:hex(crypto:strong_rand_bytes(12))),
    Dir=filename:join("/tmp","damage-mm-trial-"++Suffix),
    ok=file:make_dir(Dir),ok=file:change_mode(Dir,8#700),
    Old=application:get_env(damage,mm_state_dir),
    try
        ok=application:set_env(damage,mm_state_dir,Dir),
        {ok,C}=damage_mm_config:validate(#{expected_uid=><<"42">>,enabled=>false,
            levels=>2,max_order_usdt=><<"1">>,max_daily_submitted_usdt=><<"1000">>,
            buy_budget_usdt=><<"2">>,sell_budget_base=><<"20">>,reserve_usdt=><<"0.25">>,
            max_spread_bps=>20000,reference_price=>book_mid,fee_buffer_bps=>20}),
        ok=damage_mm_config:save(?S,C),
        {ok,_}=?A:start_link(),
        try
            ok=?A:set(market,market("0.00428","0.046")),
            ok=?A:set(base,dec("773798.4")),ok=?A:set(quote,dec("21.54102177240268")),
            F(C,damage_mm_disk:path(?S,journal)),
            ?assertEqual(C,damage_mm_config:load(?S))
        after ?A:stop() end
    after
        case Old of
            undefined->application:unset_env(damage,mm_state_dir);
            {ok,V}->application:set_env(damage,mm_state_dir,V)
        end,
        file:del_dir_r(Dir)
    end.

review(C,P) ->
    {ok,#{confirmation:=H}=R}=damage_mm_trial:prepare(C,?A,P),
    ?assert(is_binary(H) andalso byte_size(H)>0),
    ?assertEqual([],?A:events()), R.
placements() -> [Id||{place,Id}<-?A:events()].
active() -> ?A:active(none,?S).
remaining(C,P) -> maps:get(orders,damage_mm_cycle:journal(P,C)).
foreign() ->
    #{symbol=>?S,client_id=>damage_mm_plan:new_id(?S),order_id=><<"9001">>,
      side=><<"SELL">>,price=>dec("0.0491"),quantity=>dec(10),remaining=>dec(10),
      filled=>0,status=><<"SUBMITTED">>}.

%% End the hold on the first guard after both submissions, without sleeping.
stop_after_pair() ->
    case length(placements())>=2 of true->error(operator_stop); false->ok end.
execute(C,P,#{confirmation:=H}=R) -> execute(C,P,R,H,fun stop_after_pair/0).
execute(C,P,R,H,Guard) ->
    damage_mm_cycle:trial_execute(C,?A,P,R,{confirm_live_pair,H},Guard).
failure(Result) -> ?assertMatch({error,#{reason:=_,cleanup:=_}},Result).

single_pair_and_replay_test() -> fixture(fun(C,P) ->
    R=review(C,P),
    {Outcome,Report}=execute(C,P,R),
    ?assert(lists:member(Outcome,[ok,error])),
    ?assertMatch(#{cleanup:=confirmed},Report),
    [First,Second]=Ids=placements(),?assertNotEqual(First,Second),
    Os=[?A:order(none,I)||I<-Ids],
    ?assertEqual([<<"BUY">>,<<"SELL">>],lists:sort([maps:get(side,O)||O<-Os])),
    lists:foreach(fun(#{price:=Price,quantity:=Qty,side:=Side,status:=Status}=O)->
        ?assert(damage_mm_plan:owns(O,?S)),?assertEqual(<<"CANCELED">>,Status),
        ?assert(Price>0 andalso Qty>0 andalso mul(Price,Qty)=<dec(1)),
        case Side of
            <<"BUY">> -> ?assert(Price<dec("0.046"));
            <<"SELL">> -> ?assert(Price>dec("0.00428"))
        end
    end,Os),
    ?assertEqual(lists:sort(Ids),lists:sort([I||{cancel,I}<-?A:events()])),
    ?assertEqual([],active()),?assertEqual(#{},remaining(C,P)),
    Before=?A:events(),failure(execute(C,P,R)),?assertEqual(Before,?A:events())
end).

wrong_confirmation_test() -> fixture(fun(C,P) ->
    R=review(C,P),H=maps:get(confirmation,R),
    <<B,Rest/binary>>=H,Wrong= <<(B bxor 1),Rest/binary>>,
    failure(execute(C,P,R,Wrong,fun stop_after_pair/0)),?assertEqual([],?A:events())
end).

operator_stop_before_post_test() -> fixture(fun(C,P) ->
    R=review(C,P),
    failure(execute(C,P,R,maps:get(confirmation,R),fun()->error(operator_stop) end)),
    ?assertEqual([],?A:events()),?assertEqual(#{},remaining(C,P))
end).

changed_book_test() -> fixture(fun(C,P) ->
    R=review(C,P),ok=?A:set(market,market("0.0046","0.045")),
    failure(execute(C,P,R)),?assertEqual([],?A:events())
end).

changed_account_test() -> fixture(fun(C,P) ->
    R=review(C,P),ok=?A:set(uid,<<"43">>),
    failure(execute(C,P,R)),?assertEqual([],?A:events())
end).

balance_loss_test() -> fixture(fun(C,P) ->
    R=review(C,P),ok=?A:set(quote,0),
    failure(execute(C,P,R)),?assertEqual([],?A:events())
end).

unsafe_prepare_test() -> fixture(fun(C,P) ->
    ?assertMatch({error,_},damage_mm_trial:prepare(C#{enabled=>true},?A,P)),
    O=foreign(),ok=?A:inject(O),
    ?assertMatch({error,_},damage_mm_trial:prepare(C,?A,P)),
    ?assertEqual([O],active()),?assertEqual([],?A:events())
end).

external_after_review_test() -> fixture(fun(C,P) ->
    R=review(C,P),O=foreign(),ok=?A:inject(O),
    failure(execute(C,P,R)),?assertEqual([],?A:events()),?assertEqual([O],active())
end).

mid_batch_writer_test() -> fixture(fun(C,P) ->
    R=review(C,P),O=foreign(),
    Guard=fun()->case placements() of [_]->?A:inject(O); _->stop_after_pair() end end,
    failure(execute(C,P,R,maps:get(confirmation,R),Guard)),
    ?assertEqual(1,length(placements())),?assertEqual([O],active()),
    ?assertNot(lists:member({cancel,maps:get(client_id,O)},?A:events()))
end).

first_leg_fill_test() -> fixture(fun(C,P) ->
    R=review(C,P),
    Guard=fun()->case placements() of
        [Id] ->
            O=?A:order(none,Id),
            ?A:inject(O#{status=><<"FILLED">>,filled=>maps:get(quantity,O),remaining=>0});
        _ -> stop_after_pair()
    end end,
    failure(execute(C,P,R,maps:get(confirmation,R),Guard)),
    ?assertEqual(1,length(placements())),?assertEqual([],active())
end).

unknown_first_submission_test() -> fixture(fun(C,P) ->
    R=review(C,P),ok=?A:set(mode,invisible_timeout),
    ?assertMatch({error,#{cleanup:=pending}},execute(C,P,R)),
    [Id]=placements(),?assert(maps:is_key(Id,remaining(C,P))),
    failure(execute(C,P,R)),?assertEqual([Id],placements()),
    ?assertMatch({error,_},damage_mm_trial:prepare(C,?A,P))
end).

accepted_timeout_test() -> fixture(fun(C,P) ->
    R=review(C,P),ok=?A:set(mode,accept_timeout),
    ?assertMatch({error,#{cleanup:=confirmed}},execute(C,P,R)),
    ?assertEqual(1,length(placements())),?assertEqual([],active()),
    ?assertEqual(#{},remaining(C,P))
end).

rejection_test() -> fixture(fun(C,P) ->
    R=review(C,P),ok=?A:set(mode,reject),
    ?assertMatch({error,#{cleanup:=confirmed}},execute(C,P,R)),
    ?assertEqual(1,length(placements())),?assertEqual([],active()),
    ?assertEqual(#{},remaining(C,P)),
    failure(execute(C,P,R)),?assertEqual(1,length(placements()))
end).

cancel_unconfirmed_test() -> fixture(fun(C,P) ->
    R=review(C,P),ok=?A:set(cancel_mode,timeout),
    ?assertMatch({error,#{cleanup:=pending}},execute(C,P,R)),
    ?assertEqual(2,length(placements())),?assertEqual(2,map_size(remaining(C,P))),
    ?assertMatch({error,_},damage_mm_trial:prepare(C,?A,P))
end).

malformed_venue_ack_test() ->
    Q=(foreign())#{side=><<"BUY">>},
    lists:foreach(fun(Id) ->
        ?assertEqual({unknown,invalid_exchange_identifier},
            damage_mm_coinstore:place_with(Q,fun(_)->#{ordId=>Id} end))
    end,[0,<<"0">>,<<"-1">>,<<"unknown">>]).

expiry_and_tampering_test() -> fixture(fun(C,P) ->
    R=review(C,P),
    ?assertMatch({error,#{reason:=live_preview_expired}},execute(C,P,
        R#{expires_ms=>maps:get(expires_ms,R)-121000,issued_ms=>maps:get(issued_ms,R)-121000})),
    failure(execute(C,P,R#{lifetime_ms=>3600000})),
    failure(execute(C,P,R#{sell=>#{price=><<"0.95">>}})),
    ?assertEqual([],?A:events())
end).

saved_limits_test() -> fixture(fun(C,P) ->
    ?assertMatch({error,spread_requires_explicit_reference},
                 damage_mm_trial:prepare(C#{max_spread_bps=>500},?A,P)),
    ?assertMatch({error,incompatible_pair_policy},
                 damage_mm_trial:prepare(C#{reference_price=><<"0.02514">>},?A,P)),
    J=damage_mm_cycle:journal(P,C),
    ok=damage_mm_disk:write(P,J#{submitted=>dec(999)}),
    ?assertEqual({error,daily_submission_limit},damage_mm_trial:prepare(C,?A,P)),
    ?assertEqual([],?A:events())
end).

own_visible_in_public_book_test() -> fixture(fun(C,P) ->
    R=review(C,P),
    Guard=fun() ->
        case placements() of
            [Id] ->
                #{price:=Price,quantity:=Qty}=?A:order(none,Id),
                M=market("0.00428","0.046"),
                ?A:set(market,M#{bid=>Price,bids=>[{Price,Qty}|maps:get(bids,M)]});
            _ -> stop_after_pair()
        end
    end,
    ?assertMatch({error,#{reason:=operator_stop,cleanup:=confirmed}},
                 execute(C,P,R,maps:get(confirmation,R),Guard)),
    ?assertEqual(2,length(placements())),?assertEqual([],active())
end).

external_at_own_price_test() -> fixture(fun(C,P) ->
    R=review(C,P),
    Guard=fun() ->
        case placements() of
            [Id] ->
                #{price:=Price,quantity:=Qty}=?A:order(none,Id),
                M=market("0.00428","0.046"),
                ?A:set(market,M#{bid=>Price,bids=>[{Price,Qty+dec(1)}|maps:get(bids,M)]});
            _ -> stop_after_pair()
        end
    end,
    ?assertMatch({error,#{reason:=market_changed_during_placement,cleanup:=confirmed}},
                 execute(C,P,R,maps:get(confirmation,R),Guard)),
    ?assertEqual(1,length(placements())),?assertEqual([],active())
end).

public_evidence_test() -> fixture(fun(C,P) ->
    R=review(C,P),
    Guard=fun() ->
        case placements() of
            [B,S] ->
                #{price:=Bid,quantity:=BQ}=?A:order(none,B),
                #{price:=Ask,quantity:=AQ}=?A:order(none,S),
                M=market("0.00428","0.046"),
                ok=?A:set(market,M#{bid=>Bid,ask=>Ask,
                    bids=>[{Bid,BQ}|maps:get(bids,M)],asks=>[{Ask,AQ}|maps:get(asks,M)]}),
                self()!stop_pair,ok;
            _ -> ok
        end
    end,
    ?assertMatch({error,#{reason:=operator_stop,cleanup:=confirmed}},
                 execute(C,P,R,maps:get(confirmation,R),Guard)),
    #{pair_verified_ms:=Verified,public_pair_seen_ms:=Visible,trial_open:=false,
      trial_orders:=[#{status:= <<"CANCELED">>},#{status:= <<"CANCELED">>}]}=
        damage_mm_trial:status(damage_mm_cycle:journal(P,C)),
    ?assert(is_integer(Verified) andalso is_integer(Visible))
end).
