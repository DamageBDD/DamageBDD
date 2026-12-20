-module(erm_shop_ui_tests).
-include_lib("eunit/include/eunit.hrl").

%% The isolated runner puts an in-memory damage_cln fixture on its own code path.
%% Never exercise the actual merchant node from a general rebar test run.
-ifdef(ERM_SHOP_TEST_NODE).
shop_test_() ->
    {foreach, fun setup/0, fun cleanup/1,
      [fun demo_isolation/0, fun preview_and_search/0, fun woolworths_flow/0, fun woocommerce_flow/0,
       fun offline_demo/0, fun store_selection/0, fun unavailable_then_recover/0,
       fun settle_after_restart/0, fun close_during_create/0,
       fun expiry_then_retry/0, fun amount_mismatch/0, fun stale_writer/0]}.

setup() ->
    Parent = os:getenv("XDG_STATE_HOME"),
    Dir = filename:join(Parent,integer_to_list(erlang:unique_integer([positive]))),
    true = os:putenv("XDG_STATE_HOME",Dir),
    ok = damage_cln:init(),
    ok = application:set_env(erm,shop,damage_cln:config()),
    {ok, Sup} = gtknode4_sup:start_link(#{mode => fake,backend => erm_games_ui_fake}),
    unlink(Sup),
    ok = gtknode4:await_ready(1000),
    {Sup, Parent}.

cleanup({Sup,Parent}) ->
    erm_shop:close(),
    true = ets:delete(damage_cln),
    application:unset_env(erm,shop),
    true = os:putenv("XDG_STATE_HOME",Parent),
    gen_server:stop(Sup).

ref(Name) ->
    gen_server:call(gtkgs:server(),{read,whereis(erm_shop),Name,id}).
children(R) -> [R|lists:append([children(C) || C <- gtkgs:read(R,children)])].
button(Data) ->
    hd([R || R <- children(ref(shop_page)), gtkgs:read(R,data) =:= Data]).
click(Name) when is_atom(Name) -> click(ref(Name));
click({gtkgs_ref,_,_}=R) -> ok = gtkgs:inject(R,clicked,#{});
click(Action) -> click(button(Action)).
property(Name,Key) -> gtkgs:read(ref(Name),Key).
wait(Check) -> wait(Check,200).
wait(Check,N) ->
    case Check() of
        true -> ok;
        false when N > 0 -> timer:sleep(10),wait(Check,N-1);
        false -> error({timeout,erm_shop:status()})
    end.
status(Key,Value) -> wait(fun() -> maps:get(Key,erm_shop:status(),none) =:= Value end).
view(V) -> status(view,V).
ready() -> status(busy,false).
pending() ->
    status(phase,pending), ready(),
    ?assertMatch({gtkgs_ref,_,_},ref(shop_copy)).
add_mug() ->
    ok = erm_shop:show(), view(shop),
    click({change,<<"mug">>,1}), status(quantity,1),
    click(shop_primary), view(cart).

demo_isolation() ->
    %% A demo never inherits a live merchant or closes an existing cashier.
    {ok, Demo} = erm_shop_demo:start(),
    status(mode, preview),
    add_mug(),
    click(shop_primary), view(preview),
    ?assertEqual(0, damage_cln:value(creates)),
    ok = erm_shop_demo:stop(Demo),
    ok = erm_shop:show(),
    status(mode, live),
    Live = whereis(erm_shop),
    ?assertEqual({error, {already_started, Live}}, erm_shop_demo:start_link()),
    ?assertEqual({error, not_preview}, erm_shop_demo:stop(Live)),
    ?assertEqual(Live, whereis(erm_shop)).

preview_and_search() ->
    ok = application:unset_env(erm,shop),
    ok = erm_shop:show(),
    Pid = whereis(erm_shop), ok = erm_shop:show(), ?assertEqual(Pid,whereis(erm_shop)),
    Search = ref(shop_search),
    ok = gtkgs:inject(Search,changed,#{text => <<"mug">>}),
    wait(fun() -> property(shop_reset,show) =:= true end),
    ?assertEqual(Search, ref(shop_search)),
    ?assertEqual([], [R || R <- children(ref(shop_page)), gtkgs:read(R,data) =:= {detail,<<"cap">>}]),
    click({save,<<"mug">>}),
    wait(fun() -> property(shop_saved,label) =:= <<"Saved  1">> end),
    click(shop_saved), view(saved), click({detail,<<"mug">>}), view(detail),
    click({change,<<"mug">>,1}),status(quantity,1),
    click(shop_primary),view(cart),
    click({change,<<"mug">>,1}),status(quantity,2),
    ?assertEqual(<<"6,400 sats">>,property(shop_total,text)),
    click(shop_primary),view(preview),
    ?assertEqual(0,damage_cln:value(creates)),
    ok = erm_shop:close(), ok = erm_shop:show(), status(quantity,2),
    click(shop_primary), view(cart), click({remove,<<"mug">>}), status(quantity,0).

woolworths_flow() ->
    ok = application:unset_env(erm,shop),
    Prev = os:getenv("XDG_CACHE_HOME"),
    true = os:putenv("XDG_CACHE_HOME",filename:join(os:getenv("XDG_STATE_HOME"),"cache")),
    Get = fun(_) ->
        Row = #{code => <<"000042">>,product_name => <<"Bread">>,quantity => <<"600 g">>,
                stores_tags => [<<"woolworths">>],countries_tags => [<<"en:australia">>]},
        {ok,iolist_to_binary(json:encode(#{page => 1,page_size => 100,count => 1,products => [Row]}))}
    end,
    Fetch = fun() -> erm_shop_off:fetch(Get,fun timer:sleep/1) end,
    {ok,P} = gen_server:start_link({local,erm_shop_catalogue},erm_shop_catalogue,{test,Fetch,3600},[]),
    try
        add_mug(), click(shop_home), view(shop),
        click(button(try_woolworths)), status(mode,woolworths), status(quantity,0),
        Id = <<"off-000042">>,
        wait(fun() -> maps:is_key(Id,maps:get(cards,sys:get_state(erm_shop))) end),
        click({detail,Id}),view(detail),
        click({change,Id,1}),status(quantity,1),
        click(shop_primary),view(cart),
        click({change,Id,1}),status(quantity,2),
        ?assertEqual(<<"A$8.00">>,property(shop_total,text)),
        click({collection,drive_up}),view(cart),
        click(button(copy_project)), wait(fun() -> property(shop_notice,show) =:= true end),
        ?assertEqual(erm_shop_ui:project_url(),maps:get(clipboard_text,property(erm_shop_window,options))),
        click(shop_primary),view(pay),ready(),status(phase,scan),
        click(button(demo_cancel)),view(cart),status(quantity,2),
        click(shop_primary),view(pay),ready(),
        click(shop_primary),status(phase,wallet),
        {demo_confirm,Order} = property(shop_primary,data),
        click(shop_primary),view(receipt),status(quantity,0),status(orders,1),
        whereis(erm_shop) ! {gtkgs,ignored,click,{demo_confirm,Order},[]},
        status(orders,1),
        click(shop_primary),status(view,receipt),
        wait(fun() -> property(shop_primary,data) =:= {demo_progress,Order,preparing} end),
        ok = erm_shop:close(),
        application:set_env(erm,shop,#{mode => woolworths,estimates_cents => #{<<"000042">> => 999}}),
        ok = erm_shop:show(),click(shop_orders),view(orders),
        click({receipt,Order}),view(receipt),
        click(shop_primary),wait(fun() -> property(shop_primary,data) =:= {demo_progress,Order,ready} end),
        click(shop_primary),wait(fun() -> property(shop_primary,data) =:= {nav,shop} end),
        {ok,_,#{orders := [#{outcome := collected,total_cents := 800,collection := drive_up}]}} = erm_shop_store:open(woolworths),
        {ok,_,#{cart := #{<<"mug">> := 1}}} = erm_shop_store:open(preview),
        {ok,_,#{orders := []}} = erm_shop_store:open(live),
        ?assertEqual(0,damage_cln:value(creates))
    after
        erm_shop:close(),
        gen_server:stop(P),
        true = os:putenv("XDG_CACHE_HOME",Prev)
    end.

woocommerce_flow() ->
    ok = application:unset_env(erm,shop),
    Prev = os:getenv("XDG_CACHE_HOME"),
    true = os:putenv("XDG_CACHE_HOME",filename:join(os:getenv("XDG_STATE_HOME"),"cache")),
    Name = <<"Fixture Grocer">>,
    Site = #{url => <<"https://grocer.example">>,name => Name},
    ok = application:set_env(erm,shop_woocommerce,Site),
    {ok,#{key := Key}} = erm_shop_woocommerce:configure(Site),
    Row = #{code => <<"1">>,name => <<"Carrots">>,category => <<"Veg">>,sku => <<"CAR">>,
            aud_cents => 349,limit => 2,on_sale => true},
    Sold = Row#{code := <<"2">>,name := <<"Potatoes">>,limit := 0},
    Woo = fun(_) -> {ok,#{total => 2,products => [Row,Sold]}} end,
    {ok,P} = gen_server:start_link({local,erm_shop_catalogue},erm_shop_catalogue,
        {test,fun() -> {error,offline} end,Woo,woocommerce,3600},[]),
    try
        ok = erm_shop:show(),click(button(try_woocommerce)),status(catalogue,woocommerce),
        Id = <<"wc-",Key/binary,"-1">>, Disabled = <<"wc-",Key/binary,"-2">>,
        wait(fun() -> maps:is_key(Id,maps:get(cards,sys:get_state(erm_shop))) end),
        ?assertEqual(false,gtkgs:read(button({change,Disabled,1}),enable)),
        whereis(erm_shop) ! {gtkgs,ignored,click,{change,Disabled,1},[]},
        status(quantity,0),
        click({detail,Id}),view(detail),click({change,Id,1}),status(quantity,1),
        click(shop_home),view(shop),click({change,Id,1}),status(quantity,2),
        ?assertEqual(false,gtkgs:read(button({change,Id,1}),enable)),
        click(button(sample_shop)),status(mode,preview),
        click(button(try_woolworths)),status(catalogue,woocommerce),status(quantity,2),
        wait(fun() -> maps:is_key(Id,maps:get(cards,sys:get_state(erm_shop))) end),
        ?assertEqual(true,property(shop_notice,show)),
        click({store,coles}),wait(fun() -> property(shop_notice,show) =:= true end),
        status(catalogue,woocommerce),
        click(shop_primary),view(cart),
        ?assertEqual(<<"A$6.98">>,property(shop_total,text)),
        click(shop_primary),view(pay),ready(),status(phase,scan),
        click(shop_primary),status(phase,wallet),
        {demo_confirm,Order} = property(shop_primary,data),
        click(shop_primary),view(receipt),status(orders,1),status(quantity,0),
        ok = erm_shop:close(),
        {ok,_,#{orders := [#{id := Order,total_cents := 698,
                            woocommerce := #{key := Key,name := Name}}]}} = erm_shop_store:open(woolworths),
        {ok,_,#{orders := []}} = erm_shop_store:open(live),
        ok = erm_shop:show(),click(button(try_woolworths)),status(catalogue,woolworths),
        ok = erm_shop:close(),ok = application:set_env(erm,shop,#{mode => woocommerce}),
        ok = erm_shop:show(),status(catalogue,woocommerce),status(orders,1),
        click(shop_orders),view(orders),click({receipt,Order}),view(receipt),
        ?assertEqual(0,damage_cln:value(creates))
    after
        erm_shop:close(),gen_server:stop(P),
        application:unset_env(erm,shop_woocommerce),
        true = os:putenv("XDG_CACHE_HOME",Prev)
    end.

store_selection() ->
    Prev = os:getenv("XDG_CACHE_HOME"),
    true = os:putenv("XDG_CACHE_HOME",filename:join(os:getenv("XDG_STATE_HOME"),"cache")),
    ok = application:set_env(erm,shop_catalogue_export,filename:absname("priv/shop/off-au.jsonl")),
    try
        application:set_env(erm,shop,#{mode => woolworths}),
        ok = erm_shop:show(),view(shop),
        Loaded = fun(Store) -> wait(fun() ->
            S = sys:get_state(erm_shop),
            case maps:get(catalogue,S,#{}) of
                #{origin := file,store := Store,syncing := false} -> true;
                _ -> false
            end end) end,
        Loaded(woolworths),
        click({store,coles}),Loaded(coles),
        [#{id := Id}|_] = maps:get(products,maps:get(config,sys:get_state(erm_shop))),
        click({change,Id,1}),status(quantity,1),
        click({store,australia}), wait(fun() -> property(shop_notice,show) =:= true end),
        ?assertMatch(#{store := coles},erm_shop_catalogue:status()),
        ok = erm_shop:close(),
        ok = erm_shop:show(),Loaded(coles),status(quantity,1),
        click(shop_primary),view(cart),click({remove,Id}),status(quantity,0),
        click(shop_home),view(shop),click({store,australia}),Loaded(australia),
        ?assertEqual(0,damage_cln:value(creates))
    after
        erm_shop:close(),
        case whereis(erm_shop_catalogue) of undefined -> ok; P -> gen_server:stop(P) end,
        application:unset_env(erm,shop_catalogue_export),
        true = os:putenv("XDG_CACHE_HOME",Prev)
    end.

offline_demo() ->
    Prev = os:getenv("XDG_CACHE_HOME"),
    true = os:putenv("XDG_CACHE_HOME",filename:join(os:getenv("XDG_STATE_HOME"),"cache")),
    {ok,P} = gen_server:start_link({local,erm_shop_catalogue},erm_shop_catalogue,
                                   {test,fun() -> {error,offline} end,3600},[]),
    try
        application:set_env(erm,shop,#{mode => woolworths}),
        ok = erm_shop:show(),view(shop),
        wait(fun() -> maps:is_key(catalogue,sys:get_state(erm_shop)) end),
        click(button(use_samples)), view(shop),
        click({change,<<"off-sample-1">>,1}),status(quantity,1),
        click(shop_primary), view(cart),
        click(shop_primary), view(pay),ready(),click(shop_primary),status(phase,wallet),
        click(shop_primary),view(receipt),status(orders,1),
        ?assertEqual(0,damage_cln:value(creates))
    after
        erm_shop:close(), gen_server:stop(P),
        true = os:putenv("XDG_CACHE_HOME",Prev)
    end.

unavailable_then_recover() ->
    add_mug(), damage_cln:set(network,<<"bitcoin">>),
    click(shop_primary),
    wait(fun() -> binary:match(property(shop_notice,text),<<"different Bitcoin">>) =/= nomatch end),
    view(cart), ?assertEqual(0,damage_cln:value(creates)),
    damage_cln:set(network,<<"regtest">>), click(shop_primary), pending(),
    damage_cln:set(state,offline),click(shop_primary),
    wait(fun() -> property(shop_notice,show) =:= true end),
    ?assertNotMatch({gtkgs_ref,_,_}, ref(shop_copy)),
    damage_cln:set(state,unpaid), click(shop_primary),
    wait(fun() -> is_tuple(ref(shop_copy)) andalso element(1,ref(shop_copy)) =:= gtkgs_ref end),
    pending(), ?assertEqual(1,damage_cln:value(creates)).

settle_after_restart() ->
    add_mug(), click(shop_primary), click(shop_primary), pending(),
    click(shop_copy),
    wait(fun() -> maps:is_key(clipboard_text,property(erm_shop_window,options)) end),
    #{bolt11 := Bolt} = damage_cln:value(row),
    ?assertEqual(Bolt,maps:get(clipboard_text,property(erm_shop_window,options))),
    ok = erm_shop:close(), damage_cln:set(state,{paid,0}),
    ok = erm_shop:show(), view(receipt),status(quantity,0),
    ?assertEqual(1,damage_cln:value(creates)),
    ?assertEqual(nomatch,binary:match(term_to_binary(erm_shop:status()),Bolt)),
    click(shop_orders), view(orders),
    click(shop_primary),wait(fun() -> property(shop_notice,show) =:= true end),
    {ok,_,#{orders := [#{id := Id,outcome := paid}]}} = erm_shop_store:open(live),
    click({receipt,Id}),view(receipt),
    ?assertEqual([],filelib:wildcard(filename:join(os:getenv("XDG_RUNTIME_DIR"),"erm-shop-qr-*"))).

close_during_create() ->
    add_mug(), damage_cln:set(delay,3000), click(shop_primary),
    wait(fun() -> damage_cln:value(row) =/= undefined end),
    ok = erm_shop:close(), ok = erm_shop:show(), pending(),
    ?assertEqual(1,damage_cln:value(creates)).

expiry_then_retry() ->
    add_mug(),damage_cln:set(age,901),click(shop_primary),
    status(phase,pending),ready(),
    ?assertNotMatch({gtkgs_ref,_,_},ref(shop_copy)),
    ?assertEqual(0,maps:get(orders,erm_shop:status())),
    damage_cln:set(state,expired),click(shop_primary),view(receipt),status(quantity,1),
    damage_cln:set(age,0),damage_cln:set(state,unpaid),
    click(shop_primary),view(cart),click(shop_primary),pending(),
    ?assertEqual(2,damage_cln:value(creates)).

amount_mismatch() ->
    add_mug(),click(shop_primary),pending(),
    damage_cln:set(state,{paid,1}),click(shop_primary),view(receipt),
    {ok,_,#{orders := [#{outcome := review} = O]}} = erm_shop_store:open(live),
    ?assertEqual([{lightning,3200001,0},{suspense,0,3200001}],erm_shop_model:journal(O)).

stale_writer() ->
    add_mug(),
    {ok,S,M} = erm_shop_store:open(live),
    {ok,_,_} = erm_shop_store:append(S,M,{basket,#{},[]}),
    click(shop_primary),view(blocked),
    ?assertEqual(0,damage_cln:value(creates)).
-endif.
