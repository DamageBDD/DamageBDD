%% Run only in the private temporary directory created by run.sh.
-module(erm_locate_tests).
-include_lib("eunit/include/eunit.hrl").

-ifdef(ERM_LOCATE_ISOLATED).
local_search_test_() -> {timeout, 30, fun local_search/0}.
local_search() ->
    Dir = unicode:characters_to_binary(filename:join(os:getenv("XDG_STATE_HOME"), "Project files")),
    A = filename:join(Dir, <<"Alpha.erl">>),
    B = filename:join(Dir, <<"Beta\n$(echo hello).erl">>),
    ok = filelib:ensure_dir(A),
    ok = file:write_file(A, <<"same">>), ok = file:write_file(B, <<"same">>),
    {ok, Sup} = gtknode4_sup:start_link(#{mode => fake, backend => erm_games_ui_fake,
                                         gs => #{test_mode => true}}),
    unlink(Sup),
    try
        {ok, Pid} = erm_locate:show(),
        ok = erm_locate:show(),
        Window = maps:get(window, sys:get_state(Pid)),
        Widgets = collect(Window, #{}),
        W = fun(K) -> maps:get(K, Widgets) end,
        Click = fun(K) -> ok = gtkgs:inject(W(K), clicked, #{}) end,
        Read = fun(K, Property) -> gtkgs:read(W(K), Property) end,
        Set = fun(K, T) ->
            ok = gtkgs:config(W(K), {text, T}),
            ok = gtkgs:inject(W(K), changed, #{text => T})
        end,
        wait(fun() -> Read(locate_panel, show) end),
        ?assertEqual(<<"SHA-256 off">>, Read(locate_hash, label)),
        Click(locate_schedule),
        wait(fun() -> Read(locate_schedule_panel, show) andalso Read(locate_watch_save, enable) end),
        ?assertEqual(false, Read(locate_panel, show)),
        ?assertEqual(<<"300">>, Read(locate_interval, text)),
        Click(locate_autostart),
        wait(fun() -> contains(Read(locate_autostart, label), <<"Off">>) end),
        Set(locate_interval, <<"86401">>),
        Click(locate_watch_save),
        wait(fun() -> contains(Read(locate_schedule_note, label), <<"86400">>) end),
        Set(locate_interval, <<"600">>), Set(locate_daily, <<"24:00">>),
        Click(locate_watch_save),
        wait(fun() -> contains(Read(locate_schedule_note, label), <<"HH:MM">>) end),
        %% Without a running supervisor, a reload may fail. Local search must
        %% remain usable and the two panels must not cover one another.
        Click(locate_watch_reload),
        wait(fun() -> not contains(Read(locate_schedule_note, label), <<"HH:MM">>) andalso
                      Read(locate_watch_save, enable) end),
        Click(locate_folders),
        wait(fun() -> Read(locate_panel, show) andalso not Read(locate_schedule_panel, show) end),
        Set(locate_dir, <<"relative/path">>),
        Click(locate_index),
        wait(fun() -> contains(Read(locate_summary, label), <<"absolute">>) end),
        Set(locate_dir, Dir),
        Click(locate_hash), Click(locate_index),
        wait(fun() -> contains(Read(locate_summary, label), <<"2 hashed">>) end),
        Set(locate_query, <<"beta">>),
        Set(locate_query, <<"ALPHA">>),
        wait(fun() -> contains(Read(locate_detail, label), <<"Alpha.erl">>) end),
        ?assert(contains(Read(locate_detail, label), <<"Recorded SHA-256">>)),
        Click(locate_copy),
        wait(fun() -> Read(locate_window, clipboard_text) =:= A end),
        Click(locate_same),
        wait(fun() -> length(Read(locate_results, items)) =:= 2 end),
        Click(locate_duplicates),
        wait(fun() -> contains(Read(locate_message, label), <<"Duplicates">>) end),
        [_, Row2] = Read(locate_results, items),
        ?assertNot(contains(Row2, <<"\n">>)),
        ok = gtkgs:inject(W(locate_results), selection_changed, #{index => 1}),
        Click(locate_copy),
        wait(fun() -> Read(locate_window, clipboard_text) =:= B end),
        ?assert(contains(Read(locate_detail, label), <<"Verified SHA-256">>)),
        ok = file:delete(A),
        Click(locate_update),
        wait(fun() -> contains(Read(locate_summary, label), <<"1 hashed">>) end),
        Click(locate_history),
        wait(fun() -> contains(Read(locate_message, label), <<"Path history">>) end),
        [Latest | _] = Read(locate_results, items),
        ?assert(contains(Latest, <<"removed">>)),
        ?assertEqual(<<"Find this version">>, Read(locate_same, label)),
        Click(locate_same),
        wait(fun() -> contains(Read(locate_message, label), <<"Current copies">>) end),
        ?assert(contains(Read(locate_detail, label), <<"Beta">>)),
        Click(locate_copy),
        wait(fun() -> Read(locate_window, clipboard_text) =:= B end),
        Click(locate_folders),
        ok = gtkgs:inject(W(locate_roots), selection_changed, #{index => 0}),
        wait(fun() -> Read(locate_hash, label) =:= <<"SHA-256 on">> end),
        Click(locate_hash), Click(locate_index),
        wait(fun() -> contains(Read(locate_summary, label), <<"0 hashed">>) end),
        ok = gtkgs:inject(Window, hidden, #{}),
        wait(fun() -> whereis(erm_locate) =:= undefined end),
        ?assertEqual([], gtkgs:stylesheets())
    after
        erm_locate:close(), gen_server:stop(Sup)
    end.

collect(Ref, Acc) ->
    Next = case gtkgs:read(Ref, name) of undefined -> Acc; K -> Acc#{K => Ref} end,
    lists:foldl(fun collect/2, Next, gtkgs:read(Ref, children)).

contains(Bin, Fragment) -> binary:match(Bin, Fragment) =/= nomatch.

wait(F) -> wait(F, 250).
wait(F, 0) -> ?assert(F());
wait(F, N) -> case F() of true -> ok; _ -> timer:sleep(15), wait(F, N - 1) end.
-endif.
