-module(erm_appearance_ui_tests).
-include_lib("eunit/include/eunit.hrl").

%% Never change a developer's desktop or shopping data in a general test run.
-ifdef(ERM_APPEARANCE_ISOLATED).
appearance_test_() ->
    {foreach,fun setup/0,fun cleanup/1,
     [fun live_update/0,fun failed_apply/0,fun provider_lifecycle/0,
      fun failed_write/0,fun repair_invalid/0,fun external_refresh/0]}.

setup() ->
    Home = os:getenv("HOME"),
    Id = integer_to_list(erlang:unique_integer([positive])),
    true = os:putenv("XDG_CONFIG_HOME",filename:join([Home,Id,"config"])),
    true = os:putenv("XDG_STATE_HOME",filename:join([Home,Id,"state"])),
    ok = application:set_env(erm,shop,#{mode => preview}),
    {ok,Sup} = gtknode4_sup:start_link(#{mode => fake,backend => erm_appearance_fake}),
    unlink(Sup),
    ok = gtknode4:await_ready(1000),
    Sup.

cleanup(Sup) ->
    ok = erm_appearance:close(),
    ok = erm_shop:close(),
    ok = erm_gym:close(),
    gen_server:stop(Sup).

ref(App,Name) -> gen_server:call(gtkgs:server(),{read,whereis(App),Name,id}).
tree(R) -> [R|lists:append([tree(C) || C <- gtkgs:read(R,children)])].
button(App,Root,Action) ->
    [B|_] = [R || R <- tree(ref(App,Root)),gtkgs:read(R,type) =:= button,
        action(App,gtkgs:read(R,data)) =:= Action],
    B.
action(erm_gym,{_Rev,Data}) -> Data;
action(_,Data) -> Data.

%% Event delivery precedes the GTKGS event-log entry. Await that entry before
%% asking the owner for its state, even if the action replaces the whole page.
inject(Ref,Event,Payload) ->
    Cursor = gtkgs:event_cursor(),
    ok = gtkgs:inject(Ref,Event,Payload),
    {ok,_} = gtkgs:await_event(Ref,Event,Cursor,1000),
    ok.
click(Ref) -> inject(Ref,click,#{}).
choose(Data) ->
    click(button(erm_appearance,appearance_window,Data)),
    erm_appearance:status().

sheet(Name) -> gtknode4:call({inspect_sheet,atom_to_binary(Name)}).
css(Name) -> {_,Css} = sheet(Name), Css.
pair() -> {css(erm_gym_style),css(erm_shop_style)}.

base_rule(Prefs) ->
    erm_theme:render(<<"background:{{bg}};color:{{text}};font-family:{{font}};font-size:{{15px}};">>,Prefs).

assert_palette(Prefs) ->
    Base = base_rule(Prefs),
    Accent = erm_theme:render(<<"{{accent}}">>,Prefs),
    [begin
        ?assertEqual(nomatch,binary:match(Css,<<"{{">>)),
        ?assertNotEqual(nomatch,binary:match(Css,Base)),
        ?assertNotEqual(nomatch,binary:match(Css,Accent))
    end || Css <- tuple_to_list(pair())].

live_update() ->
    {ok,Gym} = erm_gym:show(),
    ok = erm_shop:show(),
    Shop = whereis(erm_shop),
    click(ref(erm_gym,gym_appearance)),
    erm_gym:status(),
    #{open := true,settings := Before} = erm_appearance:status(),
    Settings = whereis(erm_appearance),
    click(ref(erm_shop,shop_appearance)),
    erm_shop:status(),
    ?assertEqual(Settings,whereis(erm_appearance)),
    assert_palette(Before),
    OldCss = pair(),
    OldPreview = css(erm_appearance_preview),
    click(button(erm_gym,gym_window,start)),
    ?assertMatch(#{view := live},erm_gym:status()),
    Reps = ref(erm_gym,gym_reps),
    inject(Reps,change,#{text => <<"7">>}),
    click(button(erm_shop,shop_page,{change,<<"mug">>,1})),
    ?assertMatch(#{quantity := 1,mode := preview},erm_shop:status()),
    Search = ref(erm_shop,shop_search),
    inject(Search,change,#{text => <<"mug">>}),
    ?assertMatch(#{dirty := true},choose({choose,theme,clean_light})),
    ?assertNotEqual(OldPreview,css(erm_appearance_preview)),
    ?assertMatch(#{dirty := false,draft := Before},choose(revert)),
    ?assertEqual(OldPreview,css(erm_appearance_preview)),
    choose({choose,theme,clean_light}),
    choose({choose,accent,violet}),
    choose({choose,font,mono}),
    #{draft := New} = choose({choose,scale,110}),
    ?assertMatch(#{theme := clean_light,accent := violet,font := mono,scale := 110},New),
    ?assertEqual(OldCss,pair()),
    ?assertEqual(Before,erm_theme:settings()),
    ?assertMatch(#{dirty := false,settings := New},choose(apply)),
    ?assertEqual(New,erm_theme:settings()),
    assert_palette(New),
    ?assertNotEqual(nomatch,binary:match(css(erm_shop_style),<<".shop_qr {background:white;">>)),
    ?assertNotEqual(nomatch,binary:match(css(erm_shop_style),<<"/shop/mug.svg">>)),
    ?assertEqual(Gym,whereis(erm_gym)),
    ?assertEqual(Shop,whereis(erm_shop)),
    ?assertEqual(Reps,ref(erm_gym,gym_reps)),
    ?assertEqual(<<"7">>,gtkgs:read(Reps,text)),
    ?assertEqual(Search,ref(erm_shop,shop_search)),
    ?assertEqual(<<"mug">>,gtkgs:read(Search,text)),
    ?assertMatch(#{quantity := 1,orders := 0},erm_shop:status()),
    ?assertMatch(#{view := live,sets := 0},erm_gym:status()),
    ?assertEqual(erm_theme:defaults(),maps:get(draft,choose(defaults))),
    Mon = monitor(process,Settings),
    click(button(erm_appearance,appearance_window,cancel)),
    receive {'DOWN',Mon,process,Settings,normal} -> ok
    after 1000 -> error(cancel_failed) end,
    ?assertEqual(New,erm_theme:settings()),
    ok = erm_shop:close(),
    ok = erm_gym:close(),
    ok = erm_appearance:show(),
    ?assertMatch(#{settings := New,draft := New},erm_appearance:status()),
    ok = erm_shop:show(),
    {ok,_} = erm_gym:show(),
    assert_palette(New).

failed_apply() ->
    Old = (erm_theme:defaults())#{theme := midnight},
    ok = erm_theme:save(Old),
    {ok,Bytes} = file:read_file(erm_theme:path()),
    {ok,_} = erm_gym:show(),
    ok = erm_shop:show(),
    ok = erm_appearance:show(),
    Sheets = pair(),
    {N,_} = sheet(erm_gym_style),
    #{draft := New} = choose({choose,theme,clean_light}),
    ok = gtknode4:call({reject_once,<<"erm_shop_style">>}),
    ?assertMatch(#{dirty := true,draft := New,settings := Old},choose(apply)),
    ?assertEqual(true,gtkgs:read(ref(erm_appearance,appearance_notice),show)),
    ?assertEqual({ok,Bytes},file:read_file(erm_theme:path())),
    ?assertEqual(Old,erm_theme:settings()),
    ?assertEqual(Sheets,pair()),
    %% Gym was already updated before Shop rejected the replacement.
    ?assert(element(1,sheet(erm_gym_style)) >= N+2),
    ?assertMatch(#{dirty := false,settings := New},choose(apply)),
    assert_palette(New).

provider_lifecycle() ->
    Token = <<".probe { color: {{text}}; }">>,
    Literal = <<".static { color: #abcdef; }">>,
    ok = gtkgs:set_stylesheet(untouched,Literal),
    ok = gtkgs:set_themed_stylesheet(probe,Token),
    Bound = sheet(probe),
    ?assertMatch({error,_},gtkgs:set_themed_stylesheet(probe,<<".oops {color:{{missing}};}">>)),
    ?assertEqual(Bound,sheet(probe)),
    ok = gtkgs:set_themed_stylesheet(removed,Token),
    ok = gtkgs:remove_stylesheet(removed),
    ok = gtkgs:set_themed_stylesheet(replaced,Token),
    ok = gtkgs:set_stylesheet(replaced,Literal),
    Fixed = {sheet(untouched),sheet(replaced)},
    [begin
        ?assertEqual([bytes,name,updated_at],lists:sort(maps:keys(M)))
    end || M <- gtkgs:stylesheets()],
    ok = erm_theme:set_current(amber_terminal),
    ?assertEqual(amber_terminal,erm_theme:current()),
    ?assertEqual(erm_theme:render(Token,erm_theme:settings()),css(probe)),
    ?assertEqual(undefined,sheet(removed)),
    ?assertEqual(Fixed,{sheet(untouched),sheet(replaced)}).

failed_write() ->
    {ok,_} = erm_gym:show(),
    ok = erm_shop:show(),
    Old = pair(),
    ok = filelib:ensure_dir(filename:join(erm_theme:path(),"blocked")),
    ?assertMatch({error,_},erm_theme:set_current(clean_light)),
    ?assertEqual(Old,pair()),
    ?assert(filelib:is_dir(erm_theme:path())).

repair_invalid() ->
    Path = erm_theme:path(),
    ok = filelib:ensure_dir(Path),
    ok = file:write_file(Path,<<"not a configuration">>),
    ok = erm_appearance:show(),
    ?assertEqual(true,gtkgs:read(ref(erm_appearance,appearance_notice),show)),
    ?assertMatch(#{dirty := true},choose(defaults)),
    ?assertEqual(true,gtkgs:read(ref(erm_appearance,appearance_apply),enable)),
    ?assertMatch(#{dirty := false},choose(apply)),
    ?assertEqual({ok,erm_theme:defaults()},erm_theme:read()).

%% Like a separate desktop VM, replace just the file. Even a provider whose
%% window is already open must eventually receive the new palette.
external_refresh() ->
    {ok,_} = erm_gym:show(),
    ok = erm_shop:show(),
    ok = erm_appearance:show(),
    #{draft := Pending} = choose({choose,theme,clean_light}),
    New = (erm_theme:defaults())#{theme := amber_terminal,scale := 120},
    ok = erm_theme:write(New),
    Goal = base_rule(New),
    await_palette(Goal,erlang:monotonic_time(millisecond)+2000),
    assert_palette(New),
    ok = gtkgs:sync(),
    ?assertMatch(#{settings := New,draft := Pending,dirty := true},erm_appearance:status()),
    ?assertEqual(true,gtkgs:read(ref(erm_appearance,appearance_notice),show)),
    ?assertMatch(#{settings := New,draft := New,dirty := false},choose(revert)).

await_palette(Goal,Deadline) ->
    case lists:all(fun(C) -> binary:match(C,Goal) =/= nomatch end,tuple_to_list(pair())) of
        true -> ok;
        false ->
            ?assert(erlang:monotonic_time(millisecond) < Deadline),
            timer:sleep(20),
            await_palette(Goal,Deadline)
    end.
-endif.
