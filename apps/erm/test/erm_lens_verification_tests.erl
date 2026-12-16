%%% No relay connections or runtime dependency replacement. The static signed
%%% fixture uses the public test key 3 and can also exercise a real installed
%%% nostrlib_schnorr module; absence must fail closed with its exact reason.
-module(erm_lens_verification_tests).
-include_lib("eunit/include/eunit.hrl").

signed_event() ->
    #{<<"content">> => <<"Lens signed fixture">>, <<"created_at">> => 1700000000,
      <<"id">> => <<"6325d1ad15e3fc5696782a1fb040c6c204aa7815e6017b66a2780738e80b32fc">>,
      <<"kind">> => 22,
      <<"pubkey">> => <<"f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9">>,
      <<"sig">> => <<"528ffdc63dc40ba7ba0476c317c3b1d743f5d7a1e9c88696dc2ac06e289650da101d"
                     "a7542c8e20f65f0a0479f2f572371afa4da934209d521202f347ffb877c7">>,
      <<"tags">> => [[<<"imeta">>, <<"url https://example.com/clip.mp4">>,
                      <<"m video/mp4">>, <<"duration 6">>]]}.

with_feed(Fun) ->
    {ok, Pid} = erm_lens_feed:start_link(#{}),
    try Fun() after gen_server:stop(Pid) end.

schema_and_id_rejections_are_separate_test() ->
    with_feed(fun() ->
        ?assertEqual({error, invalid_event}, erm_lens_feed:ingest(#{})),
        E = (signed_event())#{<<"content">> := <<"tampered">>},
        ?assertEqual({error, bad_event_id}, erm_lens_feed:ingest(E)),
        S = erm_lens_feed:status(),
        ?assertEqual(#{invalid_event => 1, bad_event_id => 1}, maps:get(rejection_counts, S)),
        ?assertEqual({error, bad_event_id}, maps:get(last_rejection, S)),
        ?assertEqual(0, maps:get(events, S)),
        ?assertEqual(0, maps:get(verified, S))
    end).

rejection_counts_remain_bounded_test() ->
    S0 = #{rejected => 0, last_rejection => undefined},
    S = lists:foldl(fun(N, Acc) ->
        erm_lens_feed:rejected({error, {untrusted, N, binary:copy(<<"x">>, N)}}, Acc)
    end, S0, lists:seq(1, 100)),
    ?assertEqual(#{other => 100}, maps:get(rejection_counts, S)),
    ?assertEqual({error, other}, maps:get(last_rejection, S)),
    ?assertEqual(100, maps:get(rejected, S)).

missing_verifier_health_is_actionable_test() ->
    H = erm_lens_feed:health(#{}, #{available => false, reason => missing_module}),
    ?assertMatch(#{state := verifier_unavailable, reason := missing_module}, H),
    ?assertNotEqual(nomatch, binary:match(maps:get(action, H), <<"nostrlib_schnorr">>)).

rejected_health_does_not_blame_connectivity_test() ->
    S = #{model => erm_lens_model:new(#{}), rejected => 12, verified => 0,
        last_rejection => {error, bad_signature}},
    ?assertMatch(#{state := events_rejected, reason := bad_signature},
        erm_lens_feed:health(S, #{available => true})).

previous_verified_events_prevent_false_all_rejected_message_test() ->
    S = #{model => erm_lens_model:new(#{}), rejected => 12, verified => 1,
        last_rejection => {error, bad_signature}},
    ?assertMatch(#{state := ready}, erm_lens_feed:health(S, #{available => true})).

internal_undef_is_verifier_fault_not_missing_dependency_test() ->
    ?assertEqual({error, schnorr_verifier_failed},
        erm_lens_nostr:signature_result(fun() -> error(undef) end)),
    ?assertEqual({error, schnorr_verifier_failed},
        erm_lens_nostr:signature_result(fun() -> error(badarg) end)),
    ?assertEqual({error, bad_signature}, erm_lens_nostr:signature_result(fun() -> false end)),
    ?assertEqual({error, bad_signature}, erm_lens_nostr:signature_result(fun() -> {ok, true} end)).

real_signature_or_missing_dependency_test() ->
    E = signed_event(),
    ?assertEqual(maps:get(<<"id">>, E), erm_lens_nostr:id(E)),
    case erm_lens_nostr:verifier_status() of
        #{available := true} ->
            ?assertEqual(ok, erm_lens_nostr:verify(E)),
            <<_First:8, Rest/binary>> = maps:get(<<"sig">>, E),
            ?assertEqual({error, bad_signature},
                erm_lens_nostr:verify(E#{<<"sig">> := <<"0", Rest/binary>>}));
        #{available := false} ->
            ?assertEqual({error, schnorr_verifier_unavailable}, erm_lens_nostr:verify(E)),
            with_feed(fun() ->
                ?assertEqual({error, schnorr_verifier_unavailable}, erm_lens_feed:ingest(E)),
                S = erm_lens_feed:status(),
                ?assertEqual(#{schnorr_verifier_unavailable => 1}, maps:get(rejection_counts, S)),
                ?assertMatch(#{state := verifier_unavailable}, maps:get(health, S))
            end)
    end.

hot_upgrade_preserves_rejection_counts_test() ->
    {ok, S0} = erm_lens_feed:init(#{}),
    try
        S1 = erm_lens_feed:rejected({error, invalid_event}, S0),
        {ok, S2} = erm_lens_feed:code_change(old, S1, []),
        ?assertEqual(#{invalid_event => 1}, maps:get(rejection_counts, S2))
    after erm_lens_feed:terminate(normal, S0) end.
