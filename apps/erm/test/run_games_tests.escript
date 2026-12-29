#!/usr/bin/env escript
%%! +S 2
%% Focused real-process/library + fake-renderer UI tests. No store login/display.
main(_) ->
    App=filename:dirname(filename:dirname(filename:absname(escript:script_name()))),
    Root=filename:dirname(filename:dirname(App)),
    Out=filename:join([App,"_build","games_tests","ebin"]),
    ok=filelib:ensure_dir(filename:join(Out,"placeholder")),
    jsx_path(Root),
    true=code:add_patha(Out),
    Sources=["gtknode4_backend","gtknode4","gtknode4_fake","gtknode4_sup","gtkgs","erm_log",
        "erm_launcher","erm_launcher_settings","erm_cli_apps","erm_launcher_catalog","erm_appmenu","erm_menu_model",
        "erm_games_catalog","erm_games_ecai","erm_games_discovery","erm_games_runner","erm_games_store","erm_games","erm_games_benchmark","erm_games_ui"],
    Tests=[erm_games_actions_tests,erm_games_ecai_tests,erm_games_discovery_tests,erm_games_runner_tests,erm_games_store_tests,erm_games_tests,erm_games_ui_tests],
    [compile_file(filename:join([App,"src",Name++".erl"]),Out,App)||Name<-Sources],
    compile_file(filename:join([App,"test","erm_games_ui_fake.erl"]),Out,App),
    [compile_file(filename:join([App,"test",atom_to_list(M)++".erl"]),Out,App)||M<-Tests],
    case eunit:test(Tests,[verbose]) of ok->halt(0);_->halt(1) end.

jsx_path(Root)->
    Explicit=case os:getenv("ERM_GAMES_JSX_EBIN") of false->[];P->[P] end,
    Candidates=Explicit++filelib:wildcard(filename:join([Root,"_build","*","lib","jsx","ebin"]))++
        [filename:join([Root,"deps","jsx","ebin"])],
    [code:add_patha(P)||P<-Candidates,filelib:is_regular(filename:join(P,"jsx.beam"))],
    case code:ensure_loaded(jsx) of
        {module,jsx}->ok;
        _->io:format(standard_error,"Build the repository's existing jsx dependency first, or set ERM_GAMES_JSX_EBIN to its ebin directory.~n",[]),halt(1)
    end.
compile_file(Path,Out,App)->
    case compile:file(Path,[{outdir,Out},{i,filename:join(App,"src")},{d,'TEST'},
                           warnings_as_errors,report_errors,report_warnings]) of
        {ok,_}->ok;
        R->io:format(standard_error,"Compilation failed: ~ts ~p~n",[Path,R]),halt(1)
    end.
