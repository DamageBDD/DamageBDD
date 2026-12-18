%% Opt-in source development in the authenticated ERM user VM. Reuse Damage's
%% compiler/coordinator/publisher, without starting the Damage application.
-module(erm_dev_reload).
-export([start/0,start/2,sync/0,reconfigure/0,stop/0,status/0,reload/0,pause/0,resume/0]).

start() -> sync().
start(Root,Options) when is_list(Options) ->
    Candidate=defaults(Options,[{enabled,true},{root,Root}]),
    %% Invalid changes leave both a live coordinator and its configuration alone.
    case prepare(Candidate) of
        {ok,Cfg} ->
            case activate(Cfg,true) of
                {ok,_}=OK -> application:set_env(erm,dev_reload,Candidate),OK;
                Error -> Error
            end;
        disabled -> {error,explicit_start_disabled};
        Error -> Error
    end;
start(_,_) -> {error,invalid_dev_reload_options}.

sync() ->
    case prepare(application:get_env(erm,dev_reload,[{enabled,false}])) of
        disabled ->
            case owned() of
                {ok,_} -> damage_reload:stop(erm_sup);
                _ -> ok
            end,
            {ok,disabled};
        {ok,Cfg} -> activate(Cfg,false);
        Error -> Error
    end.
reconfigure() ->
    case prepare(application:get_env(erm,dev_reload,[{enabled,false}])) of
        disabled -> sync();
        {ok,Cfg} -> activate(Cfg,true);
        Error -> Error
    end.
stop() ->
    case owned() of
        {ok,_} ->
            case damage_reload:stop(erm_sup) of
                ok -> application:set_env(erm,dev_reload,[{enabled,false}]);
                Error -> Error
            end;
        {error,not_running} -> application:set_env(erm,dev_reload,[{enabled,false}]);
        Error -> Error
    end.
status() -> owned_call(fun()->(damage_reload:status())#{owner=>erm_sup} end).
reload() ->
    case owned_call(fun damage_reload:reload/0) of
        {ok, queued} = Reply ->
            gen_server:cast(erm_locate_watch, reload),
            Reply;
        Other -> Other
    end.
pause() -> owned_call(fun damage_reload:pause/0).
resume() -> owned_call(fun damage_reload:resume/0).

owned_call(Fun) ->
    case owned() of
        {ok,_} -> try Fun() catch exit:_->{error,not_running} end;
        Error -> Error
    end.
owned() ->
    case whereis(damage_reload) of
        undefined -> {error,not_running};
        Pid ->
            try supervisor:which_children(erm_sup) of
                Children -> case lists:keyfind(damage_reload,1,Children) of
                    {damage_reload,Pid,worker,_}->{ok,Pid};
                    _->{error,reload_owned_by_another_supervisor}
                end
            catch exit:_->{error,reload_owned_by_another_supervisor} end
    end.

activate(Cfg,Replace) ->
    case session_allowed() of
        ok ->
            case owned() of
                {ok,Pid} when Replace=:=false -> {ok,Pid};
                {ok,_} ->
                    case damage_reload:stop(erm_sup) of
                        ok->damage_reload:start(erm_sup,Cfg);
                        Error->Error
                    end;
                {error,not_running}->damage_reload:start(erm_sup,Cfg);
                Error->Error
            end;
        Error -> Error
    end.

session_allowed() ->
    DM=application:get_env(erm,display_manager,[]),
    Mode=case DM of M when is_map(M)->maps:get(mode,M,disabled);
                     L when is_list(L)->proplists:get_value(mode,L,disabled);
                     _->invalid end,
    case {persistent_term:get({erm,damage_dev_shell},false),Mode,whereis(erm_sup)} of
        {true,_,_}->{error,not_an_erm_user_session};
        {_,greeter,_}->{error,not_an_erm_user_session};
        {_,session_host,_}->{error,not_an_erm_user_session};
        {_,_,undefined}->{error,erm_not_started};
        {false,disabled,_}->ok;
        _->{error,not_an_erm_user_session}
    end.

prepare(Options) ->
    try
        true=is_list(Options),
        true=lists:all(fun({K,_}) when is_atom(K)->true; (_)->false end,Options),
        Keys=[K||{K,_}<-Options],
        true=length(Keys)=:=length(lists:usort(Keys)),
        case proplists:get_value(enabled,Options,false) of
            false->disabled;
            true->configuration(Options);
            _->error(invalid_enabled)
        end
    catch C:R->{error,{invalid_dev_reload_config,C,R}} end.

configuration(Options) ->
    Root=damage_reload_config:path(proplists:get_value(root,Options)),
    true=filelib:is_dir(Root),
    Apps=proplists:get_value(apps,Options,[erm]),
    true=is_list(Apps) andalso Apps=/=[] andalso length(Apps)=<16,
    true=lists:all(fun(A)->is_atom(A) andalso
        re:run(atom_to_list(A),"^[a-z][a-z0-9_]*$",[{capture,none}])=:=match end,Apps),
    AppDirs=[filename:join([Root,"apps",atom_to_list(A)])||A<-Apps],
    Sources=[filename:join(D,"src")||D<-AppDirs],
    Includes=lists:usort([D||D<-[filename:join(Root,"include")|
                         [filename:join(A,"include")||A<-AppDirs]],filelib:is_dir(D)]),
    Protected=[erm_dev_reload,erm_app,erm_sup,erm_optional_services,
               erm_user,erm_user_app,erm_user_sup,erm_dm,erm_dm_sup,
               erm_dm_greeter,erm_dm_greeter_host,erm_dm_session_host],
    UserExclude=proplists:get_value(exclude_modules,Options,[]),
    true=is_list(UserExclude),
    Merged=defaults(Options,[{mode,sources},{apps,[erm]},
                           {source_dirs,Sources},{include_dirs,Includes},
                           {load_on_start,true},{rescan_ms,1000}]),
    Safe=[{exclude_modules,lists:usort(Protected++UserExclude)}|
          proplists:delete(exclude_modules,Merged)],
    case damage_reload_config:normalize(Safe,undefined) of
        {ok,Cfg}->{ok,Cfg#{development_root=>Root}};
        Error->Error
    end.

defaults(Options,Defaults) ->
    Options++[{K,V}||{K,V}<-Defaults,not proplists:is_defined(K,Options)].
