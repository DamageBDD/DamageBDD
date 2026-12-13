-module(erm_dj_policy_tests).
-include_lib("eunit/include/eunit.hrl").

roundtrip_and_canonical_digest_test() ->
    P = (erm_dj_policy:default())#{preferred_tags => [<<"Ambient">>,<<"ambient">>]},
    {ok,Normalized} = erm_dj_policy:validate(P),
    ?assertEqual([<<"ambient">>],maps:get(preferred_tags,Normalized)),
    {ok,Bin} = erm_dj_policy:export(P),
    ?assertEqual({ok,Normalized},erm_dj_policy:import(Bin)),
    ?assertEqual(erm_dj_policy:digest(P),erm_dj_policy:digest(Normalized)),
    {ok,BinAgain} = erm_dj_policy:export(Normalized),
    ?assertEqual(Bin,BinAgain).

tamper_detection_test() ->
    {ok,Bin} = erm_dj_policy:export(erm_dj_policy:default()),
    Edited = binary:replace(Bin,<<"Open discovery">>,<<"Evil discovery">>),
    ?assertEqual({error,digest_mismatch},erm_dj_policy:import(Edited)).

closed_schema_and_no_code_test() ->
    ?assertMatch({error,_},erm_dj_policy:validate(#{module => <<"os">>})),
    ?assertMatch({error,_},erm_dj_policy:validate(#{weights => #{shell => 2}})),
    ?assertMatch({error,_},erm_dj_policy:validate(#{preferred_tags => [fun()->ok end]})),
    ?assertMatch({error,_},erm_dj_policy:validate(#{discovery => 1000000})),
    ?assertMatch({error,_},erm_dj_policy:validate(#{schema => <<"future-schema">>})),
    ?assertMatch({error,_},erm_dj_policy:validate(#{name=><<"a">>,<<"name">>=><<"b">>})).

bounded_import_test() ->
    ?assertEqual({error,package_too_large_or_invalid},
        erm_dj_policy:import(binary:copy(<<"x">>,65537))),
    ?assertEqual({error,invalid_package},erm_dj_policy:import(<<"not json">>)),
    ?assertEqual({error,invalid_package},erm_dj_policy:import(<<"{}">>)).

binary_keys_without_atom_creation_test() ->
    {ok,P} = erm_dj_policy:validate(#{<<"name">> => <<"Late night">>,
        <<"preferred_tags">> => [<<"ambient">>]}),
    ?assertEqual(<<"Late night">>,maps:get(name,P)).
