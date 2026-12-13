-module(ecai_stellar_tests).
-include_lib("eunit/include/eunit.hrl").
-define(A,ecai_stellar_attitude).
opts()->#{<<"modes">>=>[<<"sorted">>,<<"scan">>]}.
run(O)->{ok,R}=ecai_stellar_lab:run(maps:merge(opts(),O)),R.
trial(R)->hd(maps:get(<<"trials">>,maps:get(<<"evidence">>,R))).
result(R)->maps:get(<<"sorted">>,maps:get(<<"results">>,trial(R))).
status(R)->maps:get(<<"status">>,result(R)).
truth(R)->maps:get(<<"truth_metrics">>,result(R)).

rotation_geometry_test()->
    R=?A:camera(85,-5,25), V=?A:vector(90,12), W=?A:vector(55,-20),
    ?assert(abs(?A:angle(V,W)-?A:angle(?A:mv(R,V),?A:mv(R,W)))<1.0e-12),
    R2=?A:triad(V,W,?A:mv(R,V),?A:mv(R,W)),
    ?assert(?A:rotation_error(R,R2)<1.0e-12),
    ?assert(?A:rotation_error(R,R)<1.0e-12).

range_equivalence_test()->
    D=?A:degrees(), Pairs=lists:sort([{X*D,I,I+1}||{X,I}<-lists:zip([2.01,2.2499,2.25,2.2501,2.5,5.0,100.0],lists:seq(1,7))]),
    Scan=ecai_stellar_index:build(Pairs,scan), Sorted=ecai_stellar_index:build(Pairs,sorted),
    %% Exercise exactly the same bucket algorithm without pretending to have the NIF.
    Bucket=ecai_stellar_index:build(Pairs,{bucket,fun(B)->{test_address,B} end}),
    lists:foreach(fun({A,T})->
        {Expected,_,_}=ecai_stellar_index:candidates(Scan,A*D,T*D,none),
        ?assertEqual(Expected,element(1,ecai_stellar_index:candidates(Sorted,A*D,T*D,none))),
        ?assertEqual(Expected,element(1,ecai_stellar_index:candidates(Bucket,A*D,T*D,none)))
    end,[{2.25,0.0},{2.25,0.0002},{2.25,0.25},{5.0,3.0},{90,0.001},{100,0.0}]).

zero_noise_test_()->{timeout,30,fun()->
    R=run(#{<<"noise_arcsec">>=>0,<<"outliers">>=>0}),
    ?assertEqual(<<"locked">>,status(R)),
    ?assert(maps:get(<<"attitude_error_arcsec">>,truth(R))<1.0e-4),
    ?assertEqual(0,maps:get(<<"false_matches">>,truth(R))),
    ?assertEqual([true],maps:get(<<"agreement">>,maps:get(<<"evidence">>,R)))
end}.

noisy_seeded_test_()->{timeout,60,fun()->
    R=run(#{<<"trials">>=>3,<<"noise_arcsec">>=>15,<<"noise_step_arcsec">>=>15,<<"outliers">>=>2}),
    E=maps:get(<<"evidence">>,R),
    ?assertEqual([true,true,true],maps:get(<<"agreement">>,E)),
    lists:foreach(fun(T)->
        S=maps:get(<<"sorted">>,maps:get(<<"results">>,T)),
        ?assertEqual(<<"locked">>,maps:get(<<"status">>,S)),
        Metrics=maps:get(<<"truth_metrics">>,S),
        ?assertEqual(0,maps:get(<<"false_matches">>,Metrics)),
        ?assert(maps:get(<<"attitude_error_arcsec">>,Metrics)<200)
    end,maps:get(<<"trials">>,E)),
    R2=run(#{<<"trials">>=>3,<<"noise_arcsec">>=>15,<<"noise_step_arcsec">>=>15,<<"outliers">>=>2}),
    ?assertEqual(maps:get(<<"sha256">>,R),maps:get(<<"sha256">>,R2))
end}.

incomplete_and_insufficient_test()->
    R=run(#{<<"max_hypotheses">>=>1,<<"noise_arcsec">>=>0,<<"outliers">>=>0}),
    ?assertEqual(<<"incomplete">>,status(R)),
    R2=run(#{<<"observations">>=>[[1,0,0],[0,1,0],[0,0,1]]}),
    ?assertEqual(<<"no_fix">>,status(R2)),?assertEqual(null,truth(R2)).

ambiguity_test()->
    Stars=[#{<<"name">>=>integer_to_binary(A),<<"ra_deg">>=>A,<<"dec_deg">>=>60,<<"mag">>=>1}||A<-[0,90,180,270]],
    R=run(#{<<"catalogue">>=><<"custom">>,<<"stars">>=>Stars,<<"frame">>=><<"synthetic">>,<<"source">>=><<"fourfold symmetric fixture">>,
        <<"ra_deg">>=>0,<<"dec_deg">>=>90,<<"roll_deg">>=>0,<<"noise_arcsec">>=>0,<<"outliers">>=>0,<<"max_stars">>=>4}),
    ?assertEqual(<<"ambiguous">>,status(R)).

imported_vectors_test()->
    R0=run(#{<<"noise_arcsec">>=>0,<<"outliers">>=>0}),
    R=run(#{<<"noise_arcsec">>=>0,<<"observations">>=>maps:get(<<"observations">>,trial(R0))}),
    ?assertEqual(<<"locked">>,status(R)),?assertEqual(null,truth(R)),
    ?assertEqual(null,maps:get(<<"truth_ids">>,trial(R))).

receipt_replay_test_()->{timeout,30,fun()->
    R=run(#{<<"noise_arcsec">>=>0,<<"outliers">>=>0}),
    Decoded=json:decode(iolist_to_binary(json:encode(R))),
    ?assertMatch({ok,#{<<"verified">>:=true}},ecai_stellar_lab:verify(Decoded)),
    E=maps:get(<<"evidence">>,R), Tampered=E#{<<"pair_count">>=>0},
    ?assertEqual({error,evidence_checksum_mismatch},ecai_stellar_lab:verify(R#{<<"evidence">>=>Tampered})),
    ?assertMatch({ok,#{<<"verified">>:=false}},ecai_stellar_lab:verify(R#{<<"evidence">>=>Tampered,<<"sha256">>=>ecai_stellar_lab:digest(Tampered)})),
    ?assertEqual(ecai_stellar_lab:digest(#{<<"n">>=>1,<<"z">>=>0}),ecai_stellar_lab:digest(#{<<"n">>=>1.0,<<"z">>=>-0.0}))
end}.

validation_test()->
    ?assertMatch({error,_},ecai_stellar_lab:normalize(#{<<"unknown">>=>true})),
    ?assertMatch({error,_},ecai_stellar_lab:normalize(#{<<"observations">>=>[[0,0,0]]})),
    ?assertMatch({error,_},ecai_stellar_lab:normalize(#{<<"catalogue">>=><<"custom">>})),
    ?assertMatch({error,_},ecai_stellar_lab:normalize(#{<<"max_stars">>=>14,<<"outliers">>=>1})),
    ?assertMatch({error,_},ecai_stellar_lab:normalize(#{<<"trials">>=>9})),
    ?assertEqual({error,experiment_work_limit},ecai_stellar_lab:run(#{<<"catalogue">>=><<"synthetic">>,<<"synthetic_count">>=>512,
        <<"max_hypotheses">>=>20000,<<"trials">>=>8,<<"modes">>=>[<<"scan">>]})).

native_curve_test_()->{timeout,60,fun()->
    case ecai_stellar_index:native_available() of
        false->
            R=run(#{<<"modes">>=>[<<"sorted">>,<<"native">>]}),
            ?assertEqual([<<"native">>],maps:get(<<"skipped_modes">>,maps:get(<<"evidence">>,R)));
        true->
            R=run(#{<<"modes">>=>[<<"sorted">>,<<"scan">>,<<"native">>],<<"noise_arcsec">>=>0,<<"outliers">>=>0}),
            ?assertEqual([true],maps:get(<<"agreement">>,maps:get(<<"evidence">>,R))),
            ?assertEqual([],maps:get(<<"skipped_modes">>,maps:get(<<"evidence">>,R)))
    end
end}.
