-module(damage_mm_quantity_tests).
-include_lib("eunit/include/eunit.hrl").
-define(S,<<"DAMAGEUSDT">>).
-define(A,damage_mm_fake_exchange).
-define(R,damage_mm_recovery).
-define(ID,<<"dmm2-68dc1c-3c920cfc4825f6b5215a">>).

fixture(F) ->
    Old=application:get_env(damage,mm_state_dir),
    Dir=filename:join("/tmp","mm1101-"++binary_to_list(damage_mm_math:hex(crypto:strong_rand_bytes(12)))),
    ok=file:make_dir(Dir),application:set_env(damage,mm_state_dir,Dir),
    {ok,_}=?A:start_link(),
    try
        C=(damage_mm_config:defaults())#{expected_uid=><<"42">>},
        ok=damage_mm_config:save(?S,C),
        P=damage_mm_disk:path(?S,journal),
        Time=erlang:system_time(millisecond)-3600000,
        R=#{reason=>{exchange_rejected,<<"1101">>,#{http_status=>200,proxy=>direct,method=>post,
           endpoint=><<"/api/trade/order/place">>,message=><<"Insufficient quantity available">>}},
           client_id=>?ID,symbol=>?S,outcome=>unknown,recorded_ms=>Time},
        O=#{client_id=>?ID,symbol=>?S,created_ms=>Time-90,submission=>R,filled=>0,
            price=>damage_mm_math:dec(1),quantity=>damage_mm_math:dec(4),side=><<"BUY">>,
            status=>unknown,phase=>cancel_pending,lookup_state=>not_found},
        J=(damage_mm_cycle:journal(P,C))#{orders=>#{?ID=>O},last_submission=>R,submitted=>42},
        ok=damage_mm_disk:write(P,J), F(C,P,J,O),
        ?assertEqual([],?A:events())
    after
        ?A:stop(),file:del_dir_r(Dir),
        case Old of undefined->application:unset_env(damage,mm_state_dir);
            {ok,V}->application:set_env(damage,mm_state_dir,V) end
    end.
prepare(C,P) -> ?R:prepare(resolve_1101,C,?A,P,#{client_id=>?ID,decision=>confirmed_no_execution},
                           erlang:system_time(millisecond)).
repair_test() -> fixture(fun(C,P,J,O) ->
    ?A:inject(O#{client_id=><<"external">>,price=>damage_mm_math:dec(2),
                 remaining=>maps:get(quantity,O),status=><<"SUBMITTED">>}),
    ?assertMatch({ok,#{mode:=review_only,other_active_orders:=1}},
        ?R:prepare(review_1101,C,?A,P,#{client_id=>?ID},erlang:system_time(millisecond))),
    {ok,Plan}=prepare(C,P),
    ?assertEqual(J,damage_mm_cycle:journal(P,C)),
    ?assertMatch({ok,#{state:=paused}},?R:commit(?S,C,P,Plan)),
    After=damage_mm_cycle:journal(P,C),
    ?assertEqual(0,map_size(maps:get(orders,After))),
    ?assertEqual(42,maps:get(submitted,After)),
    ?assertMatch(#{quantity_refusals:=#{?ID:=#{original_intent:=O}}},After),
    ?assertEqual({error,recovery_journal_changed},?R:commit(?S,C,P,Plan)),
    ?assertMatch({ok,#{state:=paused}},damage_mm_cycle:run(?S,C,?A,P,fun()->error(forbidden) end)),
    ?assertEqual(1,length(?A:active(none,?S)))
end).
guards_test() -> fixture(fun(C,P,J,O) ->
    ?assertEqual({error,recovery_requires_pause},prepare(C#{enabled=>true},P)),
    ?A:set(uid,<<"999">>),?assertEqual({error,exchange_account_identity_changed},prepare(C,P)),
    ?A:set(uid,<<"42">>),
    R=maps:get(submission,O),
    lists:foreach(fun(Bad)->
        ok=damage_mm_disk:write(P,J#{orders=>#{?ID=>Bad},last_submission=>maps:get(submission,Bad,undefined)}),
        ?assertMatch({error,_},prepare(C,P))
    end,[O#{order_id=><<"99">>},O#{filled=>1},maps:remove(submission,O),
         O#{submission=>R#{reason=>{exchange_rejected,<<"1101">>}}}]),
    ok=damage_mm_disk:write(P,J),
    ?A:inject(O#{client_id=><<"external">>,remaining=>maps:get(quantity,O),status=><<"SUBMITTED">>}),
    ?assertEqual({error,recovery_exchange_candidate_exists},prepare(C,P))
end).
