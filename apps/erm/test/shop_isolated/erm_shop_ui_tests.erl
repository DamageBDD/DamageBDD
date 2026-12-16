-module(erm_shop_ui_tests).
-include_lib("eunit/include/eunit.hrl").

%% The isolated runner puts an in-memory damage_cln fixture on its own code path.
%% Never exercise the actual merchant node from a general rebar test run.
-ifdef(ERM_SHOP_TEST_NODE).
shop_test_() ->
    {foreach, fun setup/0, fun cleanup/1,
      [fun preview_and_search/0, fun unavailable_then_recover/0,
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
