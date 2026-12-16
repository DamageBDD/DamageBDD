-module(erm_shop_catalogue_tests).
-include_lib("eunit/include/eunit.hrl").
-ifdef(ERM_SHOP_TEST_NODE).

sample() ->
    #{total => 1222,products => [#{name => <<"Test loaf">>,category => <<"Bread">>,
        brand => <<"Test">>,quantity => <<"500 g">>,code => <<"0931111">>}]}.

worker(Fetch,Interval) ->
    {ok,P} = gen_server:start_link({local,erm_shop_catalogue},erm_shop_catalogue,{test,Fetch,Interval},[]),
    P.
await(F) -> await(F,200).
await(F,N) when N > 0 ->
    case F(erm_shop_catalogue:status()) of
        true -> ok;
        false -> timer:sleep(10), await(F,N-1)
    end;
await(_,_) -> error(erm_shop_catalogue:status()).

sync_test_() ->
    {timeout,8,fun() ->
        Parent = self(),
        Get = fun() -> Parent ! {fetch,self()}, receive R -> R end end,
        P = worker(Get,1),
        try
            First = receive {fetch,F} -> F after 1000 -> error(startup) end,
            ?assertEqual({error,syncing},erm_shop_catalogue:refresh()),
            First ! {ok,sample()},
            await(fun(#{count := N}) -> N =:= 1 end),
            ?assertEqual({error,cooldown},erm_shop_catalogue:refresh()),
            Second = receive {fetch,F2} -> F2 after 2200 -> error(periodic) end,
            Second ! {error,{retry_after,220}},
            await(fun(#{last_error := E}) -> E =:= {retry_after,220} end),
            #{count := 1,total := 1222,next_sync := At} = erm_shop_catalogue:status(),
            ?assert(At >= erlang:system_time(second)+218),
            ?assertEqual({error,cooldown},erm_shop_catalogue:refresh())
        after gen_server:stop(P) end,
        Cached = worker(Get,3600),
        try
            ?assertMatch(#{count := 1,syncing := false},erm_shop_catalogue:status()),
            ?assertEqual(maps:get(products,sample()),maps:get(products,erm_shop_catalogue:snapshot()))
        after gen_server:stop(Cached) end,
        File = filename:join([filename:basedir(user_cache,"erm"),"shop","off-au-woolworths-v1.json"]),
        ok = file:write_file(File,<<"broken">>),
        New = worker(fun() -> {error,offline} end,3600),
        try
            await(fun(#{last_error := E}) -> E =:= offline end),
            ?assertMatch(#{count := 0},erm_shop_catalogue:status())
        after gen_server:stop(New) end
    end}.

isolation_test() ->
    {ok,C0} = erm_shop_model:config(#{mode => woolworths, estimates_cents => #{<<"0931111">> => 389}}),
    C = erm_shop_model:catalogue(C0,sample()),
    ?assertEqual({error,invalid_shop_config},erm_shop_model:config(#{mode => woolworths,estimates_cents => #{<<"1">> => 0}})),
    {ok,S,M} = erm_shop_store:open(woolworths),
    ?assertEqual({error,empty_cart},erm_shop_model:checkout(M,C)),
    {ok,B} = erm_shop_model:edit(M,{change,<<"off-0931111">>,1},C),
    {ok,S1,M1} = erm_shop_store:append(S,M,B),
    {demo,#{total_cents := 389} = Q} = erm_shop_model:checkout(M1,C),
    ?assertNot(maps:is_key(total_msat,Q)),
    ?assertEqual({error,unavailable_items},erm_shop_model:checkout(M1,C0)),
    E = {demo_confirmed,Q,erlang:system_time(second)},
    ?assertEqual({error,journal_write_failed},erm_shop_store:append(S1,M1,{opened,Q})),
    ?assertEqual({error,journal_write_failed},erm_shop_store:append(S1,M1,{demo_confirmed,Q#{total_cents := 5},10})),
    {ok,S2,M2} = erm_shop_store:append(S1,M1,E),
    ?assertEqual({error,demo_only},erm_shop_store:export(S2,M2)),
    ?assertEqual({error,journal_write_failed},erm_shop_store:append(S2,M2,E)),
    ?assertEqual({error,journal_write_failed},erm_shop_store:append(S2,M2,{demo_progress,maps:get(id,Q),ready})),
    {ok,SL,ML} = erm_shop_store:open(live),
    ?assertEqual({error,journal_write_failed},erm_shop_store:append(SL,ML,E)),
    {ok,_,M2} = erm_shop_store:open(woolworths).


with_cache(Fun) ->
    Before = os:getenv("XDG_CACHE_HOME"),
    Dir = filename:join(Before,integer_to_list(erlang:unique_integer([positive]))),
    true = os:putenv("XDG_CACHE_HOME",Dir),
    try Fun()
    after
        case whereis(erm_shop_catalogue) of undefined -> ok; Pid -> gen_server:stop(Pid) end,
        application:unset_env(erm,shop_catalogue_export),
        application:unset_env(erm,shop_catalogue_daily),
        true = os:putenv("XDG_CACHE_HOME",Before)
    end.

-define(OFF_BATCH,<<"openfoodfacts_products_1797317257_1797403872.json.gz">>).

row(Code,Name,Tags) ->
    [json:encode(#{code => Code,product_name => Name,stores_tags => Tags,
                   countries_tags => [<<"en:australia">>],private_field => <<"do not save">>}),10].

fallback_test() ->
    with_cache(fun() ->
        Parent = self(),
        Search = fun(Store) -> Parent ! {search,Store},{error,{http_status,503}} end,
        Get = fun
            (<<"index.txt">>) ->
                {ok,<<"../../invalid\nopenfoodfacts_products_1797230512_1797317257.json.gz\r\n",
                      (?OFF_BATCH)/binary,"\n">>};
            (?OFF_BATCH) ->
                Parent ! {download,self()},
                receive deliver -> {ok,zlib:gzip([row(<<"0001">>,<<"Bread">>,[<<"Woolworths">>]),
                                                  row(<<"0002">>,<<"Milk">>,[<<"Coles">>])])} end
        end,
        Pid = worker({Search,Get},3600),
        receive {search,woolworths} -> ok after 1000 -> error(no_search) end,
        Job = receive {download,Pid1} -> Pid1 after 1000 -> error(no_download) end,
        #{phase := daily,count := Count,origin := bundled,search_error := {http_status,503}} =
            erm_shop_catalogue:status(),
        ?assert(Count > 0),
        ?assertMatch(#{store := coles,origin := bundled},erm_shop_catalogue:select(coles)),
        ?assertEqual({error,syncing},erm_shop_catalogue:refresh()),
        Job ! deliver,
        await(fun(#{origin := O,syncing := Busy}) -> O =:= daily andalso not Busy end),
        #{products := Coles,store := coles,search_error := {http_status,503},last_error := undefined} =
            erm_shop_catalogue:snapshot(),
        ?assert(lists:any(fun(#{code := K}) -> K =:= <<"0002">> end,Coles)),
        ?assertNot(lists:any(fun(#{code := K}) -> K =:= <<"0001">> end,Coles)),
        #{products := Woolies,store := woolworths,origin := daily} = erm_shop_catalogue:select(woolworths),
        ?assertEqual(Count+1,length(Woolies)),
        ?assertMatch(#{code := <<"0001">>},lists:last(Woolies)),
        ?assertEqual({error,cooldown},erm_shop_catalogue:refresh()),
        ?assertEqual(none,receive {search,_} -> extra_search; {download,_} -> extra_download after 0 -> none end),
        Cache = filename:join([filename:basedir(user_cache,"erm"),"shop","off-au-daily-v1.json"]),
        {ok,Data} = file:read_file(Cache),
        ?assertEqual(nomatch,binary:match(Data,<<"do not save">>)),
        gen_server:stop(Pid),
        worker({Search,Get},3600),
        ?assertMatch(#{origin := daily,products := Woolies,syncing := false},erm_shop_catalogue:snapshot())
    end).

failed_daily_test() ->
    with_cache(fun() ->
        Search = fun(_) -> {error,{http_status,503}} end,
        Get = fun(<<"index.txt">>) -> {ok,?OFF_BATCH}; (?OFF_BATCH) -> {ok,<<"truncated">>} end,
        worker({Search,Get},3600),
        await(fun(#{last_error := E}) -> E =:= {search_503,invalid_bulk} end),
        #{origin := bundled,count := Count,synced_at := undefined,next_sync := T} = erm_shop_catalogue:status(),
        ?assert(Count > 0),
        ?assert(T > erlang:system_time(second)+3500)
    end).

disabled_daily_test() ->
    with_cache(fun() ->
        ok = application:set_env(erm,shop_catalogue_daily,false),
        worker({fun(_) -> {error,{http_status,503}} end,fun(_) -> error(unexpected_download) end},3600),
        await(fun(#{last_error := E}) -> E =:= {http_status,503} end),
        ?assertMatch(#{origin := bundled},erm_shop_catalogue:status())
    end).

local_export_test() ->
    with_cache(fun() ->
        Path = filename:join(os:getenv("XDG_CACHE_HOME"),"export.gz"),
        ok = filelib:ensure_dir(Path),
        ok = file:write_file(Path,zlib:gzip([row(<<"054">>,<<"Rolls">>,[<<"Woolworths">>]),
                                             row(<<"055">>,<<"Oats">>,[<<"ALDI">>,<<"IGA">>])])),
        ok = application:set_env(erm,shop_catalogue_export,Path),
        ok = erm_shop_catalogue:ensure_started(),
        await(fun(#{origin := O}) -> O =:= file end),
        ?assertMatch(#{products := [#{code := <<"054">>}]},erm_shop_catalogue:snapshot()),
        [begin
            #{store := Store} = erm_shop_catalogue:select(Store),
            await(fun(#{origin := O}) -> O =:= file end),
            ?assertMatch(#{products := [#{code := <<"055">>}]},erm_shop_catalogue:snapshot())
         end || Store <- [aldi,iga]],
        #{store := australia} = erm_shop_catalogue:select(australia),
        await(fun(#{origin := O}) -> O =:= file end),
        ?assertMatch(#{count := 2},erm_shop_catalogue:status()),
        ?assertEqual({error,unsupported},gen_server:call(erm_shop_catalogue,{select,<<"../any">>})),
        ?assertMatch(#{store := australia},erm_shop_catalogue:status())
    end).

-endif.
