-module(erm_lens_viewport_tests).
-include_lib("eunit/include/eunit.hrl").

view(F) -> #{fraction => F, mapped => true}.

visible_selection_test() ->
    Views = #{a => view(0.8), b => view(0.2), c => view(0.0)},
    ?assertEqual(a, erm_lens_viewport:select([a,b,c], Views, undefined)),
    ?assertEqual(undefined, erm_lens_viewport:select([a], #{a => view(0.1)}, a)).

hysteresis_test() ->
    ?assertEqual(a, erm_lens_viewport:select([a,b], #{a=>view(0.50),b=>view(0.54)}, a)),
    ?assertEqual(b, erm_lens_viewport:select([a,b], #{a=>view(0.40),b=>view(0.70)}, a)).

hidden_is_never_selected_test() ->
    ?assertEqual(undefined, erm_lens_viewport:select([a],
        #{a => #{fraction=>1.0,mapped=>false}}, a)).

preload_window_test() ->
    ?assertEqual([b,c,d], erm_lens_viewport:preload([a,b,c,d,e], b, 2)),
    ?assertEqual([e], erm_lens_viewport:preload([a,b,c,d,e], e, 2)),
    ?assertEqual([], erm_lens_viewport:preload([a,b], undefined, 2)).

stable_append_test() ->
    Old = [#{id=>a},#{id=>b}],
    ?assertEqual([#{id=>a},#{id=>b},#{id=>c}],
        erm_lens_viewport:merge(Old, [#{id=>b},#{id=>c},#{id=>a}], 3)).

playback_requires_ready_visible_enabled_test() ->
    ?assert(erm_lens_viewport:playing(a,a,true,true)),
    ?assertNot(erm_lens_viewport:playing(a,b,true,true)),
    ?assertNot(erm_lens_viewport:playing(a,a,false,true)),
    ?assertNot(erm_lens_viewport:playing(a,a,true,false)),
    ?assertNot(erm_lens_viewport:playing(undefined,undefined,true,true)).

ui_video_transition_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(_) ->
        [fun ui_video_transition/0, fun ui_lazy_append_and_eviction/0]
    end}.

setup() ->
    {ok, Pid} = gtknode4_sup:start_link(#{mode=>fake, gs=>#{test_mode=>true}}),
    unlink(Pid),
    ok = gtknode4:await_ready(1000),
    Pid.
cleanup(Pid) ->
    Mon = monitor(process, Pid),
    exit(Pid, shutdown),
    receive {'DOWN',Mon,process,Pid,_} -> ok after 2000 -> error(cleanup_timeout) end.

post(N) ->
    #{id=>N, author=>binary:copy(<<"a">>,64), caption=><<"Video">>, likes=>0,
      comments=>0, reposts=>0, videos=>[#{type=>video,url=>iolist_to_binary(["https://example.com/",integer_to_list(N),".mp4"]),
      mime=><<"video/mp4">>,sha256=><<>>}], images=>[]}.

ui_video_transition() ->
    {ok, [Win]} = gtkgs:create_tree(gtkgs:server(), [
        {window,lens_window,[{map,true}], [
            {scrolled,lens_scroll,[],[{frame,lens_body,[],[]}]},
            {label,lens_status,[]}, {button,lens_play,[]}, {button,lens_sound,[]}
        ]}]),
    {ok, Init} = erm_lens_ui:init(#{show_on_start=>true,preload_ahead=>2}),
    erlang:cancel_timer(maps:get(timer,Init)),
    Fixture = filename:join("/tmp", "erm-lens-ui-" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".mp4"),
    ok = file:write_file(Fixture, <<"fake backend only">>),
    Rows = [post(N) || N <- lists:seq(1,4)],
    S0 = erm_lens_ui:render(Init#{window:=Win,rows:=Rows,snapshot_loaded:=true,
        ui_capabilities:=#{video=>true,scrolled=>true,picture=>true}}),
    Gen = maps:get(generation,S0),
    S1 = lists:foldl(fun(N,S) ->
        {noreply,Next} = erm_lens_ui:handle_info({lens_media,{Gen,N,1},{ok,unicode:characters_to_binary(Fixture)}},S), Next
    end,S0,lists:seq(1,4)),
    V1 = video(1,S1), V2 = video(2,S1), V4 = video(4,S1),
    {noreply,S2} = erm_lens_ui:handle_info({gtkgs,V1,viewport,{video,Gen,1},[view(1.0)]},S1),
    ?assertEqual(true, gtkgs:read(V1,playing)),
    ?assertEqual(false, gtkgs:read(V2,playing)),
    ?assertEqual(false,maps:get(loaded,maps:get(4,maps:get(photos,S2)))),
    {noreply,S3} = erm_lens_ui:handle_info({gtkgs,V1,viewport,{video,Gen,1},[view(0.0)]},S2),
    {noreply,S4} = erm_lens_ui:handle_info({gtkgs,V2,viewport,{video,Gen,2},[view(1.0)]},S3),
    ?assertEqual(false,gtkgs:read(V1,playing)),
    ?assertEqual(true,gtkgs:read(V2,playing)),
    ?assertEqual(true,maps:get(loaded,maps:get(4,maps:get(photos,S4)))),
    ?assertEqual(false,gtkgs:read(V4,playing)),
    S5 = erm_lens_ui:action(video_pause,S4),
    ?assertEqual(false,gtkgs:read(V2,playing)),
    {noreply,S5} = erm_lens_ui:handle_info({gtkgs,V1,viewport,{video,Gen-1,1},[view(1.0)]},S5),
    S6 = erm_lens_ui:action(video_pause,S5),
    ?assertEqual(true,gtkgs:read(V2,playing)),
    {noreply,S7} = erm_lens_ui:handle_info({gtkgs,V2,viewport,{video,Gen,2},
        [#{fraction=>0.0,mapped=>false}]},S6),
    ?assertEqual(undefined,maps:get(active_video,S7)),
    ?assertEqual(false,gtkgs:read(V2,playing)),
    {noreply,S8} = erm_lens_ui:handle_info({gtkgs,V2,viewport,{video,Gen,2},[view(1.0)]},S7),
    {noreply,S9} = erm_lens_ui:handle_info({gtkgs,V2,video_error,{video,Gen,2},
        [#{message=><<"No decoder installed">>}]},S8),
    ?assertNot(maps:is_key(2,maps:get(photos,S9))),
    ?assertEqual([1,3,4],maps:get(video_order,S9)),
    ok = file:delete(Fixture),
    {noreply,S10} = erm_lens_ui:handle_info({gtkgs,V2,viewport,{video,Gen,2},[view(0.0)]},S9),
    {noreply,S11} = erm_lens_ui:handle_info({gtkgs,V1,viewport,{video,Gen,1},[view(1.0)]},S10),
    ?assertEqual(false,maps:get(ready,maps:get(1,maps:get(photos,S11)))),
    ?assertEqual(true,maps:get(requested,maps:get(1,maps:get(photos,S11)))),
    ?assertEqual(false,gtkgs:read(V1,playing)),
    {noreply,Closed} = erm_lens_ui:handle_info({gtkgs,lens_window,destroy,undefined,[]},S11),
    ?assertEqual(false,maps:get(want_visible,Closed)),
    ?assertEqual(true,maps:get(closed,Closed)),
    ok = gtkgs:destroy(Win).
video(Id,S) -> maps:get(video,maps:get(Id,maps:get(photos,S))).

ui_lazy_append_and_eviction() ->
    {ok,[Win]} = gtkgs:create_tree(gtkgs:server(), [
        {window,lens_window,[{map,true}],[
            {scrolled,lens_scroll,[],[{frame,lens_body,[],[]}]}, {label,lens_status,[]}
        ]}]),
    {ok,Init} = erm_lens_ui:init(#{show_on_start=>true,page_size=>6}),
    erlang:cancel_timer(maps:get(timer,Init)),
    Rows = [post(N) || N <- lists:seq(1,24)],
    S0 = erm_lens_ui:render(Init#{window:=Win,rows:=Rows,snapshot_loaded:=true,
        ui_capabilities:=#{video=>true,scrolled=>true,picture=>true}}),
    Gen = maps:get(generation,S0),
    V5 = video(5,S0),
    {noreply,S1} = erm_lens_ui:handle_info({gtkgs,V5,viewport,{video,Gen,5},[view(1.0)]},S0),
    ?assertEqual(12,maps:get(rendered_end,S1)),
    ?assertEqual(Rows,maps:get(rows,S1)),
    {noreply,S2} = erm_lens_ui:handle_info({gtkgs,V5,viewport,{video,Gen,5},[view(0.0)]},S1),
    V11 = video(11,S2),
    {noreply,S3} = erm_lens_ui:handle_info({gtkgs,V11,viewport,{video,Gen,11},[view(1.0)]},S2),
    ?assertEqual(18,maps:get(rendered_end,S3)),
    [First|_] = maps:get(cards,S3),
    Native = gtkgs:read(First,native_id),
    ok = gtknode4:call({config,Native,#{allocated_height=>1000}}),
    ok = gtkgs:config(lens_scroll,[{scroll_y,1500}]),
    {noreply,S4} = erm_lens_ui:handle_info({gtkgs,V11,viewport,{video,Gen,11},[view(1.0)]},S3),
    ?assertEqual(2,length(maps:get(blocks,S4))),
    ?assertEqual(12,map_size(maps:get(photos,S4))),
    ?assertEqual(484,gtkgs:read(lens_scroll,scroll_y)),
    ?assertEqual(lists:seq(7,18),maps:get(video_order,S4)),
    S5 = erm_lens_ui:action(next,S4),
    ?assertEqual(2,maps:get(page,S5)),
    ?assertEqual(lists:seq(13,18),maps:get(video_order,S5)),
    ?assertEqual(0,gtkgs:read(lens_scroll,scroll_y)),
    ok = gtkgs:destroy(Win).
