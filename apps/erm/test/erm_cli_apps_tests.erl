-module(erm_cli_apps_tests).
-include_lib("eunit/include/eunit.hrl").

catalog_has_only_supported_apps_test() ->
    Apps = erm_cli_apps:list(),
    ?assertEqual(["lens", "chat", "workbench", "robotics", "locate", "dj", "games", "gym", "shop", "appearance", "packages",
                  "player", "maps", "anatomy", "voice", "node-unlock"],
                 [Name || {Name, _} <- Apps]),
    ?assert(lists:all(fun({N,D}) -> is_list(N) andalso is_list(D) andalso D =/= [] end, Apps)).

games_action_opens_library_only_test() ->
    ?assert(lists:keymember("games-ecai", 1, erm_cli_apps:commands())),
    ?assertNot(lists:keymember("games-ecai", 1, erm_cli_apps:list())),
    Show = {erm_games, show, [ecai]},
    with_mock(#{Show => ok}, fun(Call) ->
        ?assertEqual(ok, erm_cli_apps:open_with(<<"games-ecai">>, Call)),
        ?assertEqual(Show, lists:last(calls())),
        ?assert(position({gtknode4, await_ready, [15000]}, calls()) < position(Show, calls())),
        ?assertEqual([Show], [C || {erm_games, _, _} = C <- calls()])
    end),
    with_mock(#{{application,get_env,[erm,enabled,true]} => false}, fun(Call) ->
        ?assertEqual({error, erm_disabled}, erm_cli_apps:open_with("games-ecai", Call)),
        ?assertNot(lists:member(Show, calls()))
    end).

unknown_names_never_touch_runtime_test() ->
    with_mock(#{}, fun(Call) ->
        lists:foreach(fun(Name) ->
            ?assertEqual({error, unknown_app}, erm_cli_apps:open_with(Name, Call))
        end, ["games-ecai /tmp/game", "games-ecai;halt()", "pay", "shop_demo", "erm_shop", "launcher", "erm_lens", "lens().", <<"lens;halt().">>, lens,
              ["lens"], "lens\n", binary:copy(<<"x">>, 100000)]),
        ?assertEqual([], calls())
    end).

unknown_names_do_not_create_atoms_test() ->
    with_mock(#{}, fun(Call) ->
        _ = erm_cli_apps:open_with("warmup", Call),
        Before = erlang:system_info(atom_count),
        lists:foreach(fun(N) ->
            Name = <<"cli_unknown_", (integer_to_binary(N))/binary>>,
            ?assertEqual({error, unknown_app}, erm_cli_apps:open_with(Name, Call))
        end, lists:seq(1,1000)),
        ?assertEqual(Before, erlang:system_info(atom_count))
    end).

missing_runtime_does_not_start_application_test() ->
    with_mock(#{{erlang,whereis,[erm_sup]} => undefined}, fun(Call) ->
        ?assertEqual({error, erm_not_started}, erm_cli_apps:open_with("lens", Call)),
        ?assertEqual([{erlang,whereis,[erm_sup]}], calls())
    end).

non_user_sessions_are_rejected_test() ->
    lists:foreach(fun(Config) ->
        with_mock(#{{application,get_env,[erm,display_manager,#{}]} => Config}, fun(Call) ->
            ?assertEqual({error, not_a_user_session}, erm_cli_apps:open_with("chat", Call)),
            ?assertNot(lists:member({erm_sup,start_gtknode4,[]},calls()))
        end)
    end, [#{mode=>greeter}, [{mode,session_host}]]).

invalid_session_config_is_rejected_test() ->
    with_mock(#{{application,get_env,[erm,display_manager,#{}]} => [bad]}, fun(Call) ->
        ?assertEqual({error,{invalid_config,display_manager}}, erm_cli_apps:open_with("chat",Call))
    end).

disabled_runtime_is_respected_test() ->
    with_mock(#{{application,get_env,[erm,enabled,true]} => false}, fun(Call) ->
        ?assertEqual({error,erm_disabled},erm_cli_apps:open_with("lens",Call)),
        ?assertNot(lists:member({erm_sup,start_gtknode4,[]},calls()))
    end).

gtk_start_failure_is_not_bypassed_test() ->
    lists:foreach(fun(Reason) ->
        with_mock(#{{erm_sup,start_gtknode4,[]} => {error,Reason}}, fun(Call) ->
            ?assertEqual({error,Reason},erm_cli_apps:open_with("lens",Call)),
            ?assertNot(lists:member({erm_lens,show,[]},calls()))
        end)
    end,[disabled,display_unavailable]).

gtk_ready_and_registry_are_required_test() ->
    with_mock(#{{gtknode4,await_ready,[15000]} => {error,timeout}}, fun(Call) ->
        ?assertEqual({error,{gtk_not_ready,timeout}},erm_cli_apps:open_with("maps",Call)),
        ?assertNot(lists:member({erm_maps,show,[]},calls()))
    end),
    with_mock(#{{erlang,whereis,[gtkgs]} => undefined}, fun(Call) ->
        ?assertEqual({error,gtkgs_not_started},erm_cli_apps:open_with("maps",Call))
    end).

native_catalog_calls_existing_entrypoints_test() ->
    Targets=[{"lens",erm_lens,show},{"chat",erm_chat,show},{"workbench",erm_workbench,show}, {"robotics",erm_robotics_sup,start_ui},{"locate",erm_locate,show},{"dj",erm_dj,show},{"games",erm_games,show},
             {"shop",erm_shop,show},{"packages",erm_pkg_ui,show},{"maps",erm_maps,show},{"anatomy",erm_anatomy,show},{"voice",erm_voice_widget,start},
             {"gym",erm_gym,show},{"appearance",erm_appearance,show},{"node-unlock",erm_node_unlock,show}],
    lists:foreach(fun({Name,M,F}) ->
        with_mock(#{}, fun(Call) ->
            ?assertEqual(ok,erm_cli_apps:open_with(list_to_binary(Name),Call)),
            ?assertEqual({M,F,[]},lists:last(calls())),
            GtkPos=position({gtknode4,await_ready,[15000]},calls()),
            OpenPos=position({M,F,[]},calls()),
            ?assert(GtkPos < OpenPos)
        end)
    end, Targets).

concurrent_initial_open_reveals_winner_test() ->
    with_mock(#{{erm_chat,show,[]} => {sequence,[{error,{already_started,self()}},ok]}},fun(Call) ->
        ?assertEqual(ok,erm_cli_apps:open_with("chat",Call)),
        ?assertEqual(2,length([ok || {erm_chat,show,[]} <- calls()]))
    end).

repeated_opens_keep_public_reveal_semantics_test() ->
    with_mock(#{},fun(Call) ->
        ?assertEqual(ok,erm_cli_apps:open_with("lens",Call)),
        ?assertEqual(ok,erm_cli_apps:open_with("lens",Call)),
        ?assertEqual(2,length([ok || {erm_lens,show,[]} <- calls()]))
    end).

app_errors_are_returned_test() ->
    with_mock(#{{erm_maps,show,[]} => {error,libshumate_unavailable}},fun(Call) ->
        ?assertEqual({error,libshumate_unavailable},erm_cli_apps:open_with("maps",Call))
    end),
    with_mock(#{{erm_maps,show,[]} => {raise,exit,{timeout,request}}},fun(Call) ->
        ?assertEqual({error,app_open_timeout},erm_cli_apps:open_with("maps",Call))
    end).

player_reuses_running_process_test() ->
    with_mock(#{{erlang,whereis,[erm_mpv]} => self()},fun(Call) ->
        ?assertEqual(ok,erm_cli_apps:open_with("player",Call)),
        ?assertEqual({gen_server,call,[self(),show,5000]},lists:last(calls())),
        ?assertEqual([], [A || {supervisor,start_child,A} <- calls()])
    end).

player_is_parented_by_runtime_not_cli_worker_test() ->
    with_mock(#{},fun(Call) ->
        ?assertEqual(ok,erm_cli_apps:open_with("player",Call)),
        [Spec]=[S || {supervisor,start_child,[erm_sup,S]} <- calls()],
        ?assertEqual({erm_mpv,start_link,[]},maps:get(start,Spec)),
        ?assertEqual(temporary,maps:get(restart,Spec)),
        ?assertEqual({gen_server,call,[self(),show,5000]},lists:last(calls()))
    end).

player_restarts_retained_child_spec_test() ->
    Spec=#{id=>erm_mpv,start=>{erm_mpv,start_link,[]},restart=>temporary,
           shutdown=>5000,type=>worker,modules=>[erm_mpv]},
    with_mock(#{{supervisor,start_child,[erm_sup,Spec]} => {error,already_present}},fun(Call) ->
        ?assertEqual(ok,erm_cli_apps:open_with("player",Call)),
        ?assert(lists:member({supervisor,restart_child,[erm_sup,erm_mpv]},calls()))
    end).

player_exit_during_open_never_falls_back_to_linked_start_test() ->
    with_mock(#{{gen_server,call,[self(),show,5000]} => {raise,exit,{noproc,request}}},fun(Call) ->
        ?assertEqual({error,app_unavailable},erm_cli_apps:open_with("player",Call)),
        ?assertEqual([], [A || {erm_mpv,_,A} <- calls()])
    end).

player_respects_disabled_media_test() ->
    with_mock(#{{application,get_env,[erm,media_enabled,auto]} => false},fun(Call) ->
        ?assertEqual({error,media_disabled},erm_cli_apps:open_with("player",Call)),
        ?assertNot(lists:member({erm_mpv,show,[]},calls()))
    end).

with_mock(Overrides,Fun) ->
    put(cli_app_calls,[]), put(cli_app_overrides,Overrides),
    try Fun(fun(M,F,A) ->
        Action={M,F,A}, put(cli_app_calls,[Action|get(cli_app_calls)]),
        reply(Action)
    end)
    after erase(cli_app_calls),erase(cli_app_overrides) end.
calls() -> lists:reverse(get(cli_app_calls)).
reply(Action) ->
    Overrides=get(cli_app_overrides),
    case maps:find(Action,Overrides) of
        {ok,{sequence,[Value|Rest]}} ->
            put(cli_app_overrides,Overrides#{Action=>{sequence,Rest}}), Value;
        {ok,{raise,Class,Reason}} -> erlang:raise(Class,Reason,[]);
        {ok,Value} -> Value;
        error -> default(Action)
    end.
default({erlang,whereis,[erm_sup]}) -> self();
default({erlang,whereis,[gtkgs]}) -> self();
default({erlang,whereis,[erm_mpv]}) -> undefined;
default({application,get_env,[_,_,Default]}) -> Default;
default({erm_sup,start_gtknode4,[]}) -> {ok,self()};
default({gtknode4,await_ready,[15000]}) -> ok;
default({supervisor,start_child,[erm_sup,_]}) -> {ok,self()};
default({supervisor,restart_child,[erm_sup,erm_mpv]}) -> {ok,self()};
default({gen_server,call,[_Pid,show,5000]}) -> ok;
default({erm_lens,show,[]}) -> {ok,visible};
default({erm_gym,show,[]}) -> {ok,self()};
default({erm_voice_widget,start,[]}) -> {ok,self()};
default({_,show,[]}) -> ok;
default({erm_robotics_sup,start_ui,[]}) -> {ok,self()};
default(Action) -> error({unexpected_call,Action}).
position(Value,List) -> length(lists:takewhile(fun(X)->X=/=Value end,List)).
