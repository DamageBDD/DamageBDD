-module(erm_dev_reload_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.sh").
-else.

-define(A,erm_reload_fixture_a).
-define(B,erm_reload_fixture_b).

default_disabled_does_not_start_tooling_test()->with_repo(fun(_Root)->
    application:unset_env(erm,dev_reload),
    ?assertEqual({ok,disabled},erm_dev_reload:start()),
    ?assertEqual(undefined,whereis(damage_reload))
end).

configured_sync_eagerly_loads_without_damage_start_test()->with_repo(fun(Root)->
    write_module(Root,?A,11),write_module(Root,?B,12),
    O=proplists:delete(load_on_start,options()),
    application:set_env(erm,dev_reload,[{enabled,true},{root,Root}|O]),
    {ok,_}=erm_dev_reload:sync(),
    wait_value(?A,11),wait_value(?B,12),
    ?assertMatch(#{owner:=erm_sup,event_backend:=polling},erm_dev_reload:status()),
    ?assertEqual(undefined,whereis(damage_sup))
end).

optional_bootstrap_starts_and_does_not_restart_after_stop_test()->with_repo(fun(Root)->
    write_module(Root,?A,21),write_module(Root,?B,22),
    %% Exercise the real settings reload without scanning any local directories.
    Schedule=(erm_locate_schedule:defaults())#{enabled:=false},
    ok=erm_locate_schedule:save(Schedule),
    application:set_env(erm,dev_reload,[{enabled,true},{root,Root}|options()]),
    {ok,Boot}=erm_optional_services:start_link(),unlink(Boot),
    try
        %% No manual facade sync: the real optional bootstrap timer starts it.
        wait_value(?A,21),wait_value(?B,22),
        ?assertMatch(#{last:=#{dev_reload:={ok,_},locate:={ok,_}}},erm_optional_services:status()),
        ?assertMatch(#{state:=disabled,interval:=300},erm_locate_watch:status()),
        ok=erm_locate_schedule:save(Schedule#{interval:=900}),
        ?assertEqual({ok,queued},erm_dev_reload:reload()),
        ?assertMatch(#{state:=disabled,interval:=900},erm_locate_watch:status()),
        ok=erm_dev_reload:stop(),
        ?assertMatch(#{dev_reload:={ok,disabled}},erm_optional_services:sync()),
        ?assertEqual(undefined,whereis(damage_reload))
    after gen_server:stop(Boot) end
end).

explicit_source_allowlist_is_required_test()->with_repo(fun(Root)->
    ?assertMatch({error,_},erm_dev_reload:start(Root,[])),
    ?assertEqual(undefined,whereis(damage_reload))
end).

prelogin_and_damage_shell_sessions_are_rejected_test()->with_repo(fun(Root)->
    write_module(Root,?A,1),write_module(Root,?B,10),
    OldDM=application:get_env(erm,display_manager),
    OldMarker=persistent_term:get({erm,damage_dev_shell},false),
    try
        application:set_env(erm,display_manager,#{mode=>greeter}),
        ?assertEqual({error,not_an_erm_user_session},erm_dev_reload:start(Root,options())),
        application:set_env(erm,display_manager,[{mode,session_host}]),
        ?assertEqual({error,not_an_erm_user_session},erm_dev_reload:start(Root,options())),
        application:set_env(erm,display_manager,#{mode=>disabled}),
        persistent_term:put({erm,damage_dev_shell},true),
        ?assertEqual({error,not_an_erm_user_session},erm_dev_reload:start(Root,options())),
        ?assertEqual(undefined,whereis(damage_reload))
    after
        persistent_term:put({erm,damage_dev_shell},OldMarker),
        case OldDM of undefined->application:unset_env(erm,display_manager);{ok,V}->application:set_env(erm,display_manager,V) end
    end
end).

coordinator_and_session_modules_cannot_watch_themselves_test()->with_repo(fun(Root)->
    lists:foreach(fun(M)->
        ?assertMatch({error,_},erm_dev_reload:start(Root,[{modules,[M]}]))
    end,[erm_dev_reload,erm_sup,erm_optional_services,erm_dm,damage_reload_build]),
    ?assertEqual(undefined,whereis(damage_reload))
end).

automatic_source_edit_and_no_damage_supervisor_test()->with_repo(fun(Root)->
    write_module(Root,?A,1),write_module(Root,?B,10),
    ?assertEqual(undefined,whereis(damage_sup)),
    {ok,Pid}=erm_dev_reload:start(Root,options()),
    wait_value(?A,1),wait_value(?B,10),
    ?assert(is_process_alive(Pid)),
    ?assertMatch(#{owner:=erm_sup,event_backend:=polling},erm_dev_reload:status()),
    ?assertEqual(non_existing,code:which(fs)),
    write_module(Root,?A,2),
    wait_value(?A,2),
    ?assertEqual(10,?B:value()),
    ?assertEqual([],filelib:wildcard(filename:join([Root,"apps","erm","src","*.beam"]))),
    ?assertEqual(undefined,whereis(damage_sup))
end).

auto_watcher_falls_back_when_fs_is_missing_test()->with_repo(fun(Root)->
    ?assertEqual(non_existing,code:which(fs)),
    write_module(Root,?A,41),write_module(Root,?B,42),
    Options=[{watcher,auto}|proplists:delete(watcher,options())],
    {ok,_}=erm_dev_reload:start(Root,Options),
    wait_value(?A,41),wait_value(?B,42),
    ?assertMatch(#{event_backend:=polling,configuration:=#{watcher:=auto}},erm_dev_reload:status()),
    %% No file-event fixture and no reload call: content polling sees the edit.
    write_module(Root,?A,43),wait_value(?A,43),
    ?assertEqual(undefined,whereis(damage_sup))
end).

header_change_compiles_automatically_test()->with_repo(fun(Root)->
    Header=filename:join([Root,"apps","erm","include","fixture.hrl"]),
    ok=file:write_file(Header,<<"-define(VALUE, 31).\n">>),
    Path=source(Root,?A),
    ok=file:write_file(Path,<<"-module(erm_reload_fixture_a).\n-include(\"fixture.hrl\").\n-export([value/0]).\nvalue()->?VALUE.\n">>),
    write_module(Root,?B,10),
    {ok,_}=erm_dev_reload:start(Root,options()),wait_value(?A,31),
    ok=file:write_file(Header,<<"-define(VALUE, 32).\n">>),
    wait_value(?A,32)
end).

compile_error_retains_whole_live_batch_test()->with_repo(fun(Root)->
    write_module(Root,?A,1),write_module(Root,?B,10),
    {ok,_}=erm_dev_reload:start(Root,options()),wait_value(?A,1),wait_value(?B,10),
    ok=erm_dev_reload:pause(),
    write_module(Root,?A,2),ok=file:write_file(source(Root,?B),<<"This is not Erlang.\n">>),
    ok=erm_dev_reload:resume(),
    wait_last(fun({error,_})->true;(_)->false end),
    ?assertEqual(1,?A:value()),?assertEqual(10,?B:value()),
    %% Fixing the broken source is sufficient; no manual reload call is made.
    write_module(Root,?B,20),wait_value(?A,2),wait_value(?B,20)
end).

pause_resume_and_stop_are_node_local_test()->with_repo(fun(Root)->
    write_module(Root,?A,1),write_module(Root,?B,10),
    {ok,Pid}=erm_dev_reload:start(Root,options()),wait_value(?A,1),
    ok=erm_dev_reload:pause(),write_module(Root,?A,2),
    receive after 180->ok end,
    ?assertEqual(1,?A:value()),
    ?assertMatch(#{paused:=true},erm_dev_reload:status()),
    ok=erm_dev_reload:resume(),wait_value(?A,2),
    Ref=monitor(process,Pid),ok=erm_dev_reload:stop(),
    receive {'DOWN',Ref,process,Pid,_}->ok after 1000->error(reloader_did_not_stop) end,
    ?assertEqual({error,not_running},erm_dev_reload:status()),
    write_module(Root,?A,3),receive after 180->ok end,
    ?assertEqual(2,?A:value()),?assertEqual(undefined,whereis(damage_sup))
end).

busy_old_code_defers_then_retries_without_killing_test()->with_repo(fun(Root)->
    write_module(Root,?A,1),write_module(Root,?B,10),
    {ok,_}=erm_dev_reload:start(Root,options()),wait_value(?A,1),wait_value(?B,10),
    Parent=self(),{Holder,Mon}=spawn_monitor(fun()->?A:hold(Parent) end),
    receive {holding,Holder}->ok after 1000->error(no_old_code_holder) end,
    try
        write_module(Root,?A,2),wait_value(?A,2),
        %% A third generation cannot publish while generation1 is executing.
        ok=erm_dev_reload:pause(),write_module(Root,?A,3),write_module(Root,?B,30),
        ok=erm_dev_reload:resume(),
        wait_last(fun({deferred,Ms})->lists:member(?A,Ms);(_)->false end),
        ?assert(is_process_alive(Holder)),
        ?assertEqual(2,?A:value()),?assertEqual(10,?B:value()),
        Holder!stop,
        receive {'DOWN',Mon,process,Holder,normal}->ok after 1000->error(holder_not_stopped) end,
        wait_value(?A,3),wait_value(?B,30)
    after
        Holder!stop,
        case is_process_alive(Holder) of
            true->receive {'DOWN',Mon,process,Holder,_}->ok after 1000->exit(Holder,kill) end;
            false->ok
        end,
        erlang:demonitor(Mon,[flush])
    end
end).

on_load_batch_is_rejected_without_side_effect_test()->with_repo(fun(Root)->
    write_module(Root,?A,1),write_module(Root,?B,10),
    {ok,_}=erm_dev_reload:start(Root,options()),wait_value(?A,1),wait_value(?B,10),
    ok=erm_dev_reload:pause(),write_module(Root,?A,2),
    ok=file:write_file(source(Root,?B),<<"-module(erm_reload_fixture_b).\n-on_load(init/0).\n-export([value/0]).\ninit()->persistent_term:put(erm_reload_test_on_load,ran),ok.\nvalue()->20.\n">>),
    ok=erm_dev_reload:resume(),wait_last(fun({error,_})->true;(_)->false end),
    ?assertEqual(not_run,persistent_term:get(erm_reload_test_on_load,not_run)),
    ?assertEqual(1,?A:value()),?assertEqual(10,?B:value())
end).

invalid_reconfigure_keeps_working_reloader_test()->with_repo(fun(Root)->
    write_module(Root,?A,1),write_module(Root,?B,10),
    {ok,Pid}=erm_dev_reload:start(Root,options()),wait_value(?A,1),
    ?assertMatch({error,_},erm_dev_reload:start(Root,[{modules,[?A,damage_reload]}])),
    ?assert(is_process_alive(Pid)),
    write_module(Root,?A,2),wait_value(?A,2)
end).

other_node_local_owner_is_not_stopped_test()->with_repo(fun(Root)->
    write_module(Root,?A,1),write_module(Root,?B,10),
    {ok,OtherSup}=erm_reload_test_sup:start_link(damage_sup),unlink(OtherSup),
    {ok,Cfg}=damage_reload_config:normalize([{enabled,true},{mode,sources},
        {source_dirs,[filename:join([Root,"apps","erm","src"])]},
        {modules,[?A,?B]},{watcher,poll},{rescan_ms,40}],undefined),
    try
        {ok,Other}=damage_reload:start(damage_sup,Cfg),
        ?assertMatch({error,_},erm_dev_reload:start(Root,options())),
        ?assertMatch({error,_},erm_dev_reload:stop()),
        ?assertEqual(Other,whereis(damage_reload)),?assert(is_process_alive(Other))
    after
        damage_reload:stop(damage_sup),
        Ref=monitor(process,OtherSup),exit(OtherSup,shutdown),
        receive {'DOWN',Ref,process,OtherSup,_}->ok after 1000->exit(OtherSup,kill) end
    end
end).

legacy_damage_start_status_stop_api_remains_compatible_test()->with_repo(fun(Root)->
    write_module(Root,?A,51),write_module(Root,?B,52),
    OldConfig=application:get_env(damage,code_reload),
    Absent=make_ref(),OldShell=persistent_term:get({damage_reload,shell_root},Absent),
    {ok,DamageSup}=erm_reload_test_sup:start_link(damage_sup),unlink(DamageSup),
    LegacyOptions=[{enabled,true},{mode,sources},
        {source_dirs,[filename:join([Root,"apps","erm","src"])]},
        {modules,[?A,?B]},{watcher,poll},{rescan_ms,40},{debounce_ms,10},
        {load_on_start,true},{reuse_compile_opts,false}],
    try
        persistent_term:erase({damage_reload,shell_root}),
        application:set_env(damage,code_reload,LegacyOptions),
        {ok,Pid}=damage_reload:start(),
        wait_value(?A,51),wait_value(?B,52),
        ?assertMatch(#{event_backend:=polling,last_result:={loaded,_}},damage_reload:status()),
        ?assertEqual({ok,Pid},damage_reload:start()),
        ?assertMatch({error,_},erm_dev_reload:start(Root,options())),
        ?assertEqual(Pid,whereis(damage_reload)),
        write_module(Root,?A,53),wait_value(?A,53),
        Mon=monitor(process,Pid),ok=damage_reload:stop(),
        receive {'DOWN',Mon,process,Pid,_}->ok after 1000->error(legacy_reloader_did_not_stop) end,
        ?assertEqual({error,not_running},damage_reload:status()),
        ?assertEqual({ok,LegacyOptions},application:get_env(damage,code_reload))
    after
        damage_reload:stop(),
        Ref=monitor(process,DamageSup),exit(DamageSup,shutdown),
        receive {'DOWN',Ref,process,DamageSup,_}->ok after 1000->exit(DamageSup,kill) end,
        case OldConfig of undefined->application:unset_env(damage,code_reload);{ok,V}->application:set_env(damage,code_reload,V) end,
        case OldShell of Absent->persistent_term:erase({damage_reload,shell_root});_->persistent_term:put({damage_reload,shell_root},OldShell) end
    end
end).

options()->[{watcher,poll},{mode,sources},{modules,[?A,?B]},{rescan_ms,40},{debounce_ms,10},
    {retry_ms,40},{load_on_start,true},{reuse_compile_opts,false}].
source(Root,M)->filename:join([Root,"apps","erm","src",atom_to_list(M)++".erl"]).
write_module(Root,M,V)->
    Text=io_lib:format("-module(~p).\n-export([value/0,hold/1]).\nvalue()->~p.\nhold(P)->P!{holding,self()},waiting().\nwaiting()->receive stop->ok;_->waiting() end.\n",[M,V]),
    file:write_file(source(Root,M),Text).
wait_value(M,V)->wait(fun()->try M:value()=:=V catch _:_ ->false end end,3000).
wait_last(Check)->wait(fun()->case erm_dev_reload:status() of
    #{last_result:=Result}->Check(Result);_->false end end,3000).
wait(Check,Timeout)->wait_until(Check,erlang:monotonic_time(millisecond)+Timeout).
wait_until(Check,Deadline)->case Check() of
    true->ok;
    false->case erlang:monotonic_time(millisecond)<Deadline of
        true->receive after 10->ok end,wait_until(Check,Deadline);
        false->error({condition_timeout,erm_dev_reload:status()})
    end
end.
with_repo(Fun)->
    Root=filename:join(os:getenv("ERM_RELOAD_TEST_TMP"),"repo-"++integer_to_list(erlang:unique_integer([positive,monotonic]))),
    ok=filelib:ensure_dir(filename:join([Root,"apps","erm","src","placeholder"])),
    ok=file:make_dir(filename:join([Root,"apps","erm","include"])),
    ok=file:write_file(filename:join(Root,"rebar.config"),<<"{erl_opts,[debug_info]}.\n">>),
    Previous=application:get_env(erm,dev_reload),
    {ok,Sup}=erm_reload_test_sup:start_link(),unlink(Sup),
    try Fun(Root)
    after
        _=erm_dev_reload:stop(),Ref=monitor(process,Sup),exit(Sup,shutdown),
        receive {'DOWN',Ref,process,Sup,_}->ok after 1000->exit(Sup,kill) end,
        lists:foreach(fun(M)->true=code:soft_purge(M),code:delete(M),true=code:soft_purge(M) end,[?A,?B]),
        persistent_term:erase(erm_reload_test_on_load),file:del_dir_r(Root),
        case Previous of undefined->application:unset_env(erm,dev_reload);{ok,V}->application:set_env(erm,dev_reload,V) end
    end.
-endif.
