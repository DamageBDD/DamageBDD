%% Standalone release regression tests. Optional ECAI modules are loaded only as
%% temporary protocol fixtures and are absent from the isolated runtime path.
-module(erm_dj_dependency_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.sh").
-else.

standalone_default_recommendation_keeps_service_alive_test()->with_dj(#{},fun(Pid,_)->
    ?assertEqual(non_existing,code:which(ecai_dj_package)),
    ?assertEqual(non_existing,code:which(ecai_music_recommender)),
    ?assertEqual({ok,[]},erm_dj:recommend(#{},8)),
    {ok,[First|_]}=erm_dj:recommend_tracks(tracks(),#{tags=>[<<"ambient">>]},2),
    ?assertEqual(<<"ambient">>,maps:get(id,First)),
    assert_backend(Pid,erm)
end).

standalone_policy_roundtrip_and_restart_test()->with_dj(#{},fun(Pid,Dir)->
    {ok,Baseline}=erm_dj:export_policy(),ok=erm_dj:import_policy(Baseline),
    ok=erm_dj:set_policy(#{name=><<"Standalone listener">>,preferred_tags=>[<<"ambient">>]}),
    {ok,Before}=erm_dj:export_policy(),
    ?assertNotEqual(Baseline,Before),
    ?assertMatch({error,_},erm_dj:import_policy(<<"{}">>)),
    ?assertMatch({error,_},erm_dj:set_policy(#{executable=><<"not permitted">>})),
    assert_alive(Pid),ok=erm_dj:stop(),
    {ok,Restored}=erm_dj:start_link(#{data_dir=>Dir}),unlink(Restored),
    ?assertEqual({ok,Before},erm_dj:export_policy()),
    ?assertMatch({ok,[_]},erm_dj:recommend_tracks(tracks(),#{},1)),
    assert_backend(Restored,erm)
end).


original_ecai_wire_format_remains_compatible_test()->with_dj(#{},fun(Pid,Dir)->
    Fixture=filename:join([os:getenv("DJ_DEP_APP"),"test","dj_dependency_isolated",
                           "original_ecai_policy.json.fixture"]),
    {ok,Original}=file:read_file(Fixture),
    ok=erm_dj:import_policy(Original),
    ?assertEqual({ok,Original},erm_dj:export_policy()),assert_alive(Pid),
    ok=erm_dj:stop(),{ok,Restored}=erm_dj:start_link(#{data_dir=>Dir}),unlink(Restored),
    ?assertEqual({ok,Original},erm_dj:export_policy()),
    ?assertMatch({ok,[_]},erm_dj:recommend_tracks(tracks(),#{},1)),assert_alive(Restored)
end).

invalid_requests_and_oversize_library_do_not_crash_test()->with_dj(#{},fun(Pid,_)->
    Bad=#{id=><<"bad">>,title=>{malformed,title},tags=>[]},
    ?assertMatch({error,_},erm_dj:recommend_tracks([Bad|tracks()],#{},2)),
    ?assertMatch({error,_},erm_dj:recommend_tracks(tracks(),#{tags=>not_a_list},2)),
    ?assertMatch({error,_},erm_dj:recommend_tracks(tracks(),#{},101)),
    Many=[#{id=>integer_to_binary(N),title=><<"Large library row">>,tags=>[]}||N<-lists:seq(1,10001)],
    ?assertMatch({error,_},erm_dj:recommend_tracks(Many,#{},2)),
    ?assertMatch({ok,[_]},erm_dj:recommend_tracks(tracks(),#{},1)),
    assert_backend(Pid,erm)
end).

indexed_ranking_covers_entire_catalog_and_rotates_equal_genres_test()->
    Base=#{source=>ektoplazm_catalog,title=><<"Music">>,tags=>[<<"ambient">>]},
    Ambient=[Base#{id=>integer_to_binary(N)} || N<-lists:seq(1,10001)],
    Tail=Base#{id=><<"tail">>,tags=>[<<"techno">>]},
    Disco=Base#{id=><<"disco">>,tags=>[<<"disco">>]},
    Tracks=Ambient ++ [Disco,Tail],
    { {ok,[Winner]},_}=erm_dj_engine:recommend_indexed(Tracks,#{},erm_dj_policy:default(),
        #{<<"tail">>=>2},1,#{ranking_backend=>erm}),
    ?assertEqual(<<"tail">>,maps:get(id,Winner)),
    {{ok,Top},_}=erm_dj_engine:recommend_indexed(Tracks,#{},erm_dj_policy:default(),
        #{},3,#{ranking_backend=>erm}),
    ?assertEqual([[<<"ambient">>],[<<"disco">>],[<<"techno">>]],lists:sort([maps:get(tags,T)||T<-Top])).

resident_priority_before_shortlist_and_after_hard_policy_test() ->
    Base = #{source=>ektoplazm_catalog,title=><<"Music">>,tags=>[<<"ambient">>]},
    Cold = [Base#{id=>integer_to_binary(N)} || N <- lists:seq(1,101)],
    Hot = Base#{cached=>true,id=><<"zzz">>},
    Manual = Base#{source=>ecdj,id=><<"yyy">>},
    Local = Base#{source=>playlist,id=><<"xxx">>},
    Excluded = Hot#{id=><<"000">>,tags=>[<<"excluded">>]},
    Tracks = Cold ++ [Hot,Manual,Local,Excluded],
    P = (erm_dj_policy:default())#{excluded_tags=>[<<"excluded">>]},
    C = #{cache_first=>true},
    O = #{ranking_backend=>erm},
    {{ok,Top},_} = erm_dj_engine:recommend_indexed(Tracks,C,P,#{},3,O),
    ?assertEqual([<<"xxx">>,<<"yyy">>,<<"zzz">>],lists:sort([maps:get(id,T) || T <- Top])),
    {{ok,[First,Second]},_} = erm_dj_engine:recommend_indexed(Cold ++ [Hot],C,P,#{},2,O),
    ?assertEqual(<<"zzz">>,maps:get(id,First)),
    ?assertEqual(maps:get(score,First),maps:get(score,Second)),
    %% Explicit tag preferences come before cache locality. No BPM supplied.
    Hints = C#{mood=><<"focus">>,preferred_tags=>[<<"ambient">>]},
    {{ok,[Winner]},_} = erm_dj_engine:recommend_indexed([hd(Cold),Local#{tags=>[<<"rock">>]}],Hints,P,#{},1,O),
    ?assertMatch(#{source:=ektoplazm_catalog,reasons:=#{requested_mood:=<<"focus">>}},Winner).

missing_and_incompatible_optional_interfaces_test_()->
    [?_test(with_dj(#{},fun(Pid,_)->
        case Package of absent->ok;_->fixture(ecai_dj_package,Package) end,
        case Ranker of absent->ok;_->fixture(ecai_music_recommender,Ranker) end,
        ?assertMatch({ok,[_]},erm_dj:recommend_tracks(tracks(),#{},1)),
        assert_backend(Pid,erm)
    end))||{Package,Ranker}<-[
        {"ecai_package_valid",absent},
        {absent,"ecai_ranker_valid"},
        {"ecai_package_incompatible","ecai_ranker_valid"},
        {"ecai_package_valid","ecai_ranker_incompatible"}]].

auto_uses_compatible_optional_backend_test()->with_dj(#{},fun(Pid,_)->
    fixture(ecai_dj_package,"ecai_package_valid"),
    fixture(ecai_music_recommender,"ecai_ranker_valid"),
    ?assertMatch({ok,[_]},erm_dj:recommend_tracks(tracks(),#{},1)),
    assert_backend(Pid,ecai)
end).

auto_falls_back_after_optional_fault_test_()->
    [?_test(with_dj(#{},fun(Pid,_)->
        fixture(ecai_dj_package,Package),fixture(ecai_music_recommender,Ranker),
        ?assertMatch({ok,[_]},erm_dj:recommend_tracks(tracks(),#{},1)),
        assert_backend(Pid,erm),
        #{ranking_backend:=Info}=erm_dj:status(),
        ?assert(maps:is_key(reason,Info))
    end))||{Package,Ranker}<-[
        {"ecai_package_crashes","ecai_ranker_valid"},
        {"ecai_package_mutates","ecai_ranker_valid"},
        {"ecai_package_malformed","ecai_ranker_valid"},
        {"ecai_package_valid","ecai_ranker_crashes"},
        {"ecai_package_valid","ecai_ranker_malformed"},
        {"ecai_package_valid","ecai_ranker_unknown_id"}]].

forced_ecai_failure_is_an_error_without_restart_test_()->
    [?_test(with_dj(#{ranking_backend=>ecai},fun(Pid,_)->
        case Package of absent->ok;_->fixture(ecai_dj_package,Package) end,
        case Ranker of absent->ok;_->fixture(ecai_music_recommender,Ranker) end,
        ?assertMatch({error,_},erm_dj:recommend_tracks(tracks(),#{},1)),
        assert_backend(Pid,unavailable),
        %% Policy editing and persistence are independent of forced ranker state.
        {ok,B}=erm_dj:export_policy(),ok=erm_dj:import_policy(B),assert_alive(Pid)
    end))||{Package,Ranker}<-[{absent,absent},
        {"ecai_package_valid","ecai_ranker_crashes"}]].

forced_local_ignores_broken_optional_backend_test()->with_dj(#{ranking_backend=>erm},fun(Pid,_)->
    fixture(ecai_dj_package,"ecai_package_crashes"),
    fixture(ecai_music_recommender,"ecai_ranker_crashes"),
    ?assertMatch({ok,[_]},erm_dj:recommend_tracks(tracks(),#{},1)),
    assert_backend(Pid,erm)
end).

tracks()->[#{id=><<"rock">>,title=><<"Rock song">>,artist=><<"Rock artist">>,tags=>[<<"rock">>]},
           #{id=><<"ambient">>,title=><<"Ambient song">>,artist=><<"Ambient artist">>,tags=>[<<"ambient">>]}].
assert_alive(Pid)->?assertEqual(Pid,whereis(erm_dj)),?assert(is_process_alive(Pid)).
assert_backend(Pid,Backend)->assert_alive(Pid),
    #{ranking_backend:=Info}=erm_dj:status(),?assertEqual(Backend,maps:get(backend,Info)).
with_dj(Opts,Fun)->
    clear_optional(),
    Dir=filename:join(os:getenv("DJ_DEP_TMP"),"state-"++integer_to_list(erlang:unique_integer([positive]))),
    {ok,Pid}=erm_dj:start_link(Opts#{data_dir=>Dir}),unlink(Pid),
    try Fun(Pid,Dir)
    after
        case whereis(erm_dj) of undefined->ok;_->erm_dj:stop() end,
        clear_optional(),file:del_dir_r(Dir)
    end.
fixture(Module,Variant)->
    Source=filename:join([os:getenv("DJ_DEP_APP"),"test","dj_dependency_isolated",Variant++".erl.fixture"]),
    Temp=filename:join(os:getenv("DJ_DEP_TMP"),atom_to_list(Module)++".erl"),
    {ok,_}=file:copy(Source,Temp),
    {ok,Module,Beam,[]}=compile:file(Temp,[binary,warnings_as_errors,return_errors,return_warnings]),
    code:purge(Module),code:delete(Module),
    {module,Module}=code:load_binary(Module,Temp,Beam),file:delete(Temp),ok.
clear_optional()->lists:foreach(fun(M)->code:purge(M),code:delete(M) end,
    [ecai_dj_package,ecai_music_recommender]).
-endif.
