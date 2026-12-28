%% ERM Games: local library, asynchronous discovery and explicit launch plans.
%% Started lazily in the authenticated user's VM. No new HTTP execute surface.
-module(erm_games).
-behaviour(gen_server).
-export([show/0,show/1,ensure_started/0,start_link/0,start_link/1,child_spec/0,
    snapshot/0,refresh/0,launch/1,launch/2,plan/1,plan/2,favorite/2,configure/2,save_game/1,
    remove/1,log/1,stop/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,code_change/3]).

show()->case ensure_started() of {ok,_}->erm_games_ui:show();E->E end.
show(normal)->show();
show(ecai)->case ensure_started() of {ok,_}->erm_games_ui:show(ecai);E->E end;
show(_)->{error,invalid_launch_mode}.
ensure_started()->
    case allowed() of
        ok->case whereis(?MODULE) of
            undefined->case whereis(erm_sup) of
                undefined->started(gen_server:start({local,?MODULE},?MODULE,#{},[]));
                _->case supervisor:start_child(erm_sup,child_spec()) of
                    {error,already_present}->started(supervisor:restart_child(erm_sup,?MODULE));
                    R->started(R)
                end
            end;
            P->{ok,P}
        end;
        E->E
    end.
started({ok,P})->{ok,P};
started({ok,P,_})->{ok,P};
started({error,{already_started,P}})->{ok,P};
started(E)->E.
allowed()->
    O=as_map(application:get_env(erm,games,#{})),
    D=as_map(application:get_env(erm,display_manager,#{})),
    case {application:get_env(erm,enabled,true),maps:get(enabled,O,true),maps:get(mode,D,disabled)} of
        {false,_,_}->{error,erm_disabled};
        {_,false,_}->{error,games_disabled};
        {_,_,disabled}->ok;
        _->{error,not_a_user_session}
    end.
child_spec()->#{id=>?MODULE,start=>{?MODULE,start_link,[]},restart=>transient,
    shutdown=>5000,type=>worker,modules=>[?MODULE]}.
start_link()->start_link(#{}).
start_link(O)->gen_server:start_link({local,?MODULE},?MODULE,O,[]).
snapshot()->call(snapshot).
refresh()->call(refresh).
launch(Id)->call({launch,id(Id)}).
plan(Id)->call({plan,id(Id)}).
launch(Id,normal)->launch(Id);
launch(Id,ecai)->call({launch,id(Id),ecai});
launch(_,_) -> {error,invalid_launch_mode}.
plan(Id,normal)->plan(Id);
plan(Id,ecai)->call({plan,id(Id),ecai});
plan(_,_) -> {error,invalid_launch_mode}.
favorite(Id,B)->call({favorite,id(Id),B}).
configure(Id,Launch)->call({configure,id(Id),Launch}).
save_game(G)->call({save_game,G}).
remove(Id)->call({remove,id(Id)}).
log(Id)->call({log,id(Id)}).
stop()->case whereis(?MODULE) of undefined->ok;P->gen_server:stop(P) end.
call(Q)->case ensure_started() of {ok,P}->gen_server:call(P,Q,15000);E->E end.
id(B) when is_binary(B)->B;
id(L) when is_list(L)->try unicode:characters_to_binary(L) catch _:_ ->invalid end;
id(_)->invalid.

init(Input)->
    process_flag(trap_exit,true),
    O0=maps:merge(as_map(application:get_env(erm,games,#{})),as_map(Input)),
    Home=unicode:characters_to_list(maps:get(home,O0,case os:getenv("HOME") of false->"/tmp";H->H end)),
    ConfigHome=maps:get(config_home,O0,xdg("XDG_CONFIG_HOME",filename:join(Home,".config"),O0)),
    DataHome=xdg("XDG_DATA_HOME",filename:join([Home,".local","share"]),O0),
    Data=maps:get(data_dir,O0,filename:join([DataHome,"erm","games"])),
    DefaultConfig=filename:join([ConfigHome,"erm","games.json"]),
    Path=erm_games_runner:expand(maps:get(config_path,O0,DefaultConfig),Home),
    O=O0#{home=>Home,config_home=>ConfigHome,data_dir=>Data,config_path=>Path},
    {Prefs,Error}=case erm_games_store:load(Path) of {ok,P}->{P,undefined};
        {error,R}->{erm_games_store:empty(),{preferences_load_failed,R}} end,
    S=#{opts=>O,prefs=>Prefs,config_error=>Error,discovery=>#{installs=>#{},extras=>[],runners=>#{},warnings=>[]},
        scan=>undefined,sessions=>#{},jobs=>#{},last_error=>Error,games=>[]},
    {ok,start_scan(rebuild(S))}.

handle_call(snapshot,_,S)->
    Games=[with_session(G,S)||G<-maps:get(games,S)],
    D=maps:get(discovery,S),
    {reply,#{games=>Games,scanning=>maps:get(scan,S)=/=undefined,
        runners=>maps:get(runners,D,#{}),warnings=>maps:get(warnings,D,[]),
        last_error=>maps:get(last_error,S),config_path=>maps:get(config_path,maps:get(opts,S))},S};
handle_call(refresh,_,S)->{reply,ok,start_scan(S)};
handle_call({plan,Id},_,S)->{reply,game_plan(Id,normal,S),S};
handle_call({plan,Id,ecai},_,S)->{reply,game_plan(Id,ecai,S),S};
handle_call({launch,Id},_,S)->launch_game(Id,normal,S);
handle_call({launch,Id,ecai},_,S)->launch_game(Id,ecai,S);
handle_call({favorite,Id,B},_,S) when is_boolean(B)->
    case find(Id,S) of
        {ok,_}->P=maps:get(prefs,S),F=maps:get(favorites,P),
            Next=case B of true->lists:usort([Id|F]);false->lists:delete(Id,F) end,
            save_reply(P#{favorites:=Next},S);
        E->{reply,E,S}
    end;
handle_call({configure,Id,L},_,S)->
    case {find(Id,S),erm_games_runner:normalize(L)} of
        {{ok,G},{ok,Normal}}->save_profile(#{id=>Id,title=>maps:get(title,G),launch=>Normal},S);
        {{error,_}=E,_}->{reply,E,S};
        {_,E}->{reply,E,S}
    end;
handle_call({save_game,Input},_,S) when is_map(Input)->
    Id0=maps:get(id,Input,undefined),
    Id=case Id0 of undefined->new_id();<<>>->new_id();_->id(Id0) end,
    case erm_games_store:game(Input#{id=>Id}) of
        {ok,G}->save_profile(G,S);
        E->{reply,E,S}
    end;
handle_call({remove,Id},_,S)->
    case find(Id,S) of
        {ok,#{custom:=true}}->
            case busy(Id,S) of
                true->{reply,{error,game_is_running},S};
                false->P=maps:get(prefs,S),
                    save_reply(P#{games:=maps:remove(Id,maps:get(games,P)),
                        favorites:=lists:delete(Id,maps:get(favorites,P)),
                        last_played:=maps:remove(Id,maps:get(last_played,P))},S)
            end;
        {ok,_}->{reply,{error,only_custom_games_can_be_removed},S};
        E->{reply,E,S}
    end;
handle_call({log,Id},_,S)->
    {reply,maps:get(output,maps:get(Id,maps:get(sessions,S),#{}),<<>>),S};
handle_call(_,_,S)->{reply,{error,unsupported_request},S}.
handle_cast(_,S)->{noreply,S}.

handle_info({scan_result,Ref,Result},S=#{scan:=#{ref:=Ref,monitor:=M,timer:=T}})->
    erlang:cancel_timer(T),erlang:demonitor(M,[flush]),
    case Result of
        D when is_map(D)->{noreply,rebuild(S#{scan:=undefined,discovery:=D,
            last_error:=after_successful_scan(maps:get(last_error,S),maps:get(config_error,S))})};
        _->{noreply,S#{scan:=undefined,last_error:={discovery_failed,Result}}}
    end;
handle_info({scan_timeout,Ref},S=#{scan:=#{ref:=Ref,pid:=P,monitor:=M}})->
    exit(P,kill),erlang:demonitor(M,[flush]),
    {noreply,S#{scan:=undefined,last_error:=discovery_timeout}};
handle_info({game_started,Token,Tracking},S)->
    case maps:find(Token,maps:get(jobs,S)) of
        %% Steam's ECAI wrapper exits only when the one-shot handoff has
        %% succeeded or failed. Keep both Play buttons locked until then.
        {ok,#{mode:=ecai,tracking:=handoff}} -> {noreply,S};
        {ok,#{id:=Id}}->
            Status=case Tracking of direct->running;handoff->dispatched end,
            case Tracking of handoff->erlang:send_after(8000,self(),{handoff_ready,Token});_->ok end,
            Now=erlang:system_time(second),
            S1=update_session(Id,#{status=>Status,tracking=>Tracking,last_played=>Now},S),
            P=maps:get(prefs,S1),Last=maps:get(last_played,P),
            {noreply,persist_play(P#{last_played:=Last#{Id=>Now}},S1)};
        error->{noreply,S}
    end;
handle_info({handoff_ready,Token},S)->
    %% A store client may remain alive for hours after opening a game. Its
    %% process lifetime must not permanently lock the game's Play button.
    Jobs=maps:get(jobs,S),
    case maps:find(Token,Jobs) of
        {ok,J}->{noreply,S#{jobs:=Jobs#{Token=>J#{busy=>false}}}};
        error->{noreply,S}
    end;
handle_info({game_exited,Token,Code,Output},S)->
    case take_job(Token,S) of
        {ok,Id,Job,S1}->
            Tracking=maps:get(tracking,Job),
            Status=case {Code,Tracking} of {0,direct}->ready;{0,handoff}->dispatched;_->error end,
            Error=case Code of 0->undefined;_->{launcher_exit,Code} end,
            case current_token(Id,Token,S1) of
                true->
                    S2=update_session(Id,#{status=>Status,exit_code=>Code,output=>Output,
                        error=>Error,ended_at=>erlang:system_time(second)},S1),
                    S3=case {Error,Tracking,maps:get(mode,Job,normal)} of
                        {undefined,handoff,ecai}->record_handoff(Id,S2);
                        {undefined,_,_}->S2;
                        _->S2#{last_error=>{Id,Error}}
                    end,
                    {noreply,S3};
                false->{noreply,S1}
            end;
        error->{noreply,S}
    end;
handle_info({game_failed,Token,Reason},S)->{noreply,fail_job(Token,Reason,S)};
handle_info({'DOWN',Mon,process,_,Reason},S=#{scan:=#{monitor:=Mon,timer:=T}})->
    erlang:cancel_timer(T),{noreply,S#{scan:=undefined,last_error:={discovery_worker_exit,Reason}}};
handle_info({'DOWN',Mon,process,_,Reason},S)->
    case [Token||{Token,#{monitor:=M}}<-maps:to_list(maps:get(jobs,S)),M=:=Mon] of
        [Token]->{noreply,fail_job(Token,{worker_exit,Reason},S)};
        []->{noreply,S}
    end;
handle_info(_,S)->{noreply,S}.

terminate(_,S)->
    case maps:get(scan,S,undefined) of #{pid:=P}->exit(P,kill);_->ok end,
    %% Runner workers monitor the service; closing just erm_games_ui does not
    %% affect them. ERM runtime shutdown closes its managed process ports.
    ok.
code_change(_,S,_)->{ok,S}.

record_handoff(Id,S)->
    Now=erlang:system_time(second),
    S1=update_session(Id,#{last_played=>Now},S),
    P=maps:get(prefs,S1),Last=maps:get(last_played,P),
    persist_play(P#{last_played:=Last#{Id=>Now}},S1).

start_scan(S=#{scan:=undefined})->
    Owner=self(),Ref=make_ref(),O=maps:get(opts,S),
    {P,M}=spawn_monitor(fun()->
        Result=try erm_games_discovery:scan(O) catch C:R->{C,R} end,
        Owner!{scan_result,Ref,Result}
    end),
    T=erlang:send_after(30000,self(),{scan_timeout,Ref}),
    S#{scan:=#{ref=>Ref,pid=>P,monitor=>M,timer=>T}};
start_scan(S)->S.
after_successful_scan(discovery_timeout,ConfigError)->ConfigError;
after_successful_scan({discovery_failed,_},ConfigError)->ConfigError;
after_successful_scan({discovery_worker_exit,_},ConfigError)->ConfigError;
after_successful_scan(Other,_)->Other.

rebuild(S)->
    P=maps:get(prefs,S),D=maps:get(discovery,S),Overrides=maps:get(games,P),
    Base=erm_games_catalog:all()++maps:get(extras,D,[]),
    BaseIds=[maps:get(id,G)||G<-Base],
    Custom=[G#{genre=><<"Custom">>,description=><<"Your local game or launcher.">>,
        accent=>"#77dfbb",notes=><<>>,custom=>true} || {Id,G}<-maps:to_list(Overrides),not lists:member(Id,BaseIds)],
    Probe=erm_games_ecai:probe(maps:get(opts,S)),
    Games=[build_game(G,Overrides,P,D,S,Probe)||G<-Base++Custom],
    S#{games:=Games}.
build_game(G,Overrides,P,D,S,Probe)->
    Id=maps:get(id,G),Detected=maps:get(Id,maps:get(installs,D,#{}),[]),
    Bundled=case Id of
        <<"ecai-rift-foundry">> -> erm_games_ecai:bundled(Probe);
        _ -> []
    end,
    Installed=Detected++Bundled,
    Override=maps:get(Id,Overrides,#{}),
    Options=(maps:get(opts,S))#{id=>Id},
    Auto=auto_launch(Installed,Options),
    Launch=case maps:get(launch,Override,undefined) of undefined->Auto;L->L end,
    %% Prefer the original game for ordinary Play. The bundled guest is the
    %% compute-enabled edition. Explicit profiles always override both.
    EcaiLaunch=case {maps:get(launch,Override,undefined),Bundled} of
        {undefined,[Guest]} -> Guest;
        _ -> Launch
    end,
    Configured=Launch=/=undefined,
    Check=case Launch of undefined->{error,not_configured};_->erm_games_runner:plan(Launch,Options) end,
    {Status,Reason}=case Check of {ok,_}->{ready,undefined};{error,R}->{needs_setup,R} end,
    G#{title=>maps:get(title,Override,maps:get(title,G)),launch=>Launch,
       ecai=>erm_games_ecai:describe(EcaiLaunch,Probe#{id=>Id}),ecai_launch=>EcaiLaunch,
       installs=>Installed,installed=>Installed=/=[] orelse direct_installed(Launch,Status),
       configured=>Configured,status=>Status,availability_reason=>Reason,
       favorite=>lists:member(Id,maps:get(favorites,P)),last_played=>maps:get(Id,maps:get(last_played,P),0),
       custom=>maps:get(custom,G,false)}.
auto_launch([],_) -> undefined;
auto_launch(Installs,Options) ->
    case [L || L<-Installs,element(1,erm_games_runner:plan(L,Options))=:=ok] of
        [Ready|_]->Ready;
        []->hd(Installs)
    end.
direct_installed(#{backend:=B},ready) -> lists:member(B,[native,umu,wine]);
direct_installed(_,_) -> false.
with_session(G,S)->
    Id=maps:get(id,G),
    case maps:find(Id,maps:get(sessions,S)) of
        {ok,Session}->
            State=maps:get(status,Session),
            %% A finished direct game falls back to current install readiness.
            Status=case State of ready->maps:get(status,G);_->State end,
            G#{status=>Status,session=>maps:without([output,token],Session)};
        error->G
    end.
find(Id,S)->case [G||G<-maps:get(games,S),maps:get(id,G)=:=Id] of
    [G|_]->{ok,G};[]->{error,game_not_found} end.
game_plan(Id,Mode,S)->case find(Id,S) of
    {ok,#{launch:=undefined}}->{error,not_configured};
    {ok,#{launch:=L}=G}->
        Target=case Mode of ecai->maps:get(ecai_launch,G,L);normal->L end,
        erm_games_runner:plan(Target,(maps:get(opts,S))#{id=>Id},Mode);
    E->E end.
busy(Id,S)->lists:any(fun(J=#{id:=I})->I=:=Id andalso maps:get(busy,J,true) end,maps:values(maps:get(jobs,S))).
launch_game(Id,Mode,S)->
    case {busy(Id,S),map_size(maps:get(jobs,S))>=32} of
        {true,_}->{reply,{error,already_launching_or_running},S};
        {_,true}->{reply,{error,too_many_active_launchers},S};
        {false,false}->case game_plan(Id,Mode,S) of
            {ok,Plan}->
                Token=make_ref(),{P,M}=erm_games_runner:start(self(),Token,Plan),
                Tracking=maps:get(tracking,Plan),
                Job=#{id=>Id,pid=>P,monitor=>M,tracking=>Tracking,mode=>Mode},
                Jobs=maps:get(jobs,S),
                Sessions=maps:get(sessions,S),
                S1=S#{jobs:=Jobs#{Token=>Job},last_error:=maps:get(config_error,S),
                    sessions:=Sessions#{Id=>#{status=>launching,mode=>Mode,tracking=>Tracking,token=>Token,error=>undefined,output=><<>>}}},
                {reply,{ok,launching},S1};
            {error,R}=E->{reply,E,S#{last_error:={Id,R}}}
        end
    end.
take_job(Token,S)->
    case maps:take(Token,maps:get(jobs,S)) of
        {J=#{id:=Id,monitor:=M},Jobs}->erlang:demonitor(M,[flush]),{ok,Id,J,S#{jobs:=Jobs}};
        error->error
    end.
fail_job(Token,Reason,S)->case take_job(Token,S) of
    {ok,Id,_,S1}->case current_token(Id,Token,S1) of
        true->update_session(Id,#{status=>error,error=>Reason},S1#{last_error=>{Id,Reason}});
        false->S1 end;
    error->S end.
current_token(Id,Token,S)->maps:get(token,maps:get(Id,maps:get(sessions,S),#{}),undefined)=:=Token.
update_session(Id,Patch,S)->
    Sessions=maps:get(sessions,S),Old=maps:get(Id,Sessions,#{}),
    S#{sessions:=Sessions#{Id=>maps:merge(Old,Patch)}}.

save_profile(G,S)->
    Id=maps:get(id,G),
    case busy(Id,S) of
        true->{reply,{error,game_is_running},S};
        false->P=maps:get(prefs,S),Games=maps:get(games,P),
            case map_size(Games)<512 orelse maps:is_key(Id,Games) of
                true->case persist(P#{games:=Games#{Id=>G}},S) of
                    {ok,S1}->{reply,{ok,Id},rebuild(S1#{sessions:=maps:remove(Id,maps:get(sessions,S1))})};
                    {error,R}->{reply,{error,R},S#{last_error:=R}}
                end;
                false->{reply,{error,profile_limit_reached},S}
            end
    end.
save_reply(P,S)->case persist(P,S) of
    {ok,S1}->{reply,ok,rebuild(S1)};
    {error,R}->{reply,{error,R},S#{last_error:=R}} end.
persist(_,#{config_error:=R}) when R=/=undefined->{error,R};
persist(P,S)->
    case erm_games_store:save(maps:get(config_path,maps:get(opts,S)),P) of
        ok->{ok,S#{prefs:=P,last_error:=undefined}};
        {error,R}->{error,{preferences_save_failed,R}}
    end.
persist_play(P,S)->case persist(P,S) of
    {ok,S1}->rebuild(S1);
    {error,R}->rebuild(S#{prefs:=P,last_error:=R}) end.
new_id()->list_to_binary("custom-"++integer_to_list(erlang:system_time(microsecond),36)++"-"++
    integer_to_list(erlang:unique_integer([positive]),36)).
xdg(Name,Fallback,Options)->
    case {maps:is_key(home,Options),os:getenv(Name)} of
        {false,[$/|_]=Path}->Path;
        _->Fallback
    end.
as_map(M) when is_map(M)->M;
as_map(L) when is_list(L)->try maps:from_list(L) catch _:_ ->#{} end;
as_map(_)->#{}.
