%% Discover trusted checkouts without touching the user's recent ordering.
%% CLI control is limited to a small fixed set of local, persistent settings.
%% Nothing from this file is an executable command, repo path or module name.
-module(erm_work_control).
-behaviour(gen_server).
-include_lib("kernel/include/file.hrl").
-export([start_link/1,init/1,handle_info/2,handle_cast/2,handle_call/3,
         request/3,enabled/1,configured/2,admit/5]).
-import(erm_work_worker,[path/2,status/1,public/1]).
-import(erm_work_os,[require/2]).

start_link(Profile) -> gen_server:start_link({local,?MODULE},?MODULE,Profile,[]).

init(Profile) ->
    process_flag(sensitive,true),
    self() ! discover,
    {ok,Profile}.

handle_call({admit,Sup,Repo,Profile,Owner,Q},_,S) ->
    Reply=try
        All=[P || {{repository,_},P,supervisor,_}<-supervisor:which_children(erm_work_sup),is_pid(P)],
        {ok,erm_work_pool:admit(Sup,Repo,Profile,Owner,Q,All)}
    catch throw:{work_error,Why} -> {error,Why}; _:_ -> {error,<<"Verifier resources unavailable">>} end,
    {reply,Reply,S};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
admit(Sup,Repo,Profile,Owner,Q) ->
    case Owner of
        fixture -> erm_work_pool:admit(Sup,Repo,Profile,Owner,Q,[]);
        _ ->
            case gen_server:call(?MODULE,{admit,Sup,Repo,Profile,Owner,Q},10000) of
                {ok,Result} -> Result;
                {error,Why} -> throw({work_error,Why})
            end
    end.

handle_cast(_,S) -> {noreply,S}.
handle_info(discover,Profile) ->
    %% Never wait for Git or a verifier on the desktop startup path.
    try
        Active = maps:from_list([{Home,true} ||
            {{repository,Home},_,_,_} <- supervisor:which_children(erm_work_sup)]),
        lists:foldl(fun(Entry,Seen) ->
            try discover(Entry,Seen,Profile) catch _:_ -> Seen end
        end,Active,erm_work_trust:observed_repos())
    catch _:_ -> ok end,
    erlang:send_after(1000,self(),discover),
    {noreply,Profile};
handle_info(_,S) -> {noreply,S}.

discover({Repo,Common},Seen,Default) ->
    Home = filename:join(Common,<<"erm-work">>),
    case maps:is_key(Home,Seen) of
        true -> Seen;
        false ->
            ok = erm_work_os:mkdir(Home),
            case enabled(Home) andalso not erm_work_worker:owns_queue(Home) of
                true ->
                    Spec = #{id=>{repository,Home},
                        start=>{erm_work_service,start_link,[Repo,Home,Default]},
                        restart=>temporary,shutdown=>infinity,type=>supervisor},
                    _ = supervisor:start_child(erm_work_sup,Spec);
                false -> ok
            end,
            Seen#{Home=>true}
    end;
discover(_,Seen,_) -> Seen.

%% A shared Git common directory has exactly one policy for all linked
%% worktrees. An absent policy follows the node default. Fail closed on
%% malformed settings or a symlink in place of a private regular file.
policy(Home) ->
    P = path(Home,<<"policy">>),
    case file:read_link_info(P) of
        {error,enoent} -> default;
        {ok,#file_info{type=regular,mode=M,uid=U,size=N}} when M band 8#077 =:= 0, N =< 16 ->
            require(U =:= erm_work_os:uid(),"Wrong worker policy owner"),
            case file:read_file(P) of
                {ok,<<"off">>} -> off;
                {ok,<<"default">>} -> default;
                {ok,Profile} when Profile =:= <<"eunit">>; Profile =:= <<"compile">>;
                                  Profile =:= <<"check">> -> Profile;
                _ -> throw({work_error,<<"Invalid worker policy">>})
            end;
        _ -> throw({work_error,<<"Unsafe worker policy file">>})
    end.

configured(Home,Default) ->
    case policy(Home) of default -> Default; Profile -> Profile end.

enabled(Home) ->
    try policy(Home) =/= off catch _:_ -> false end.

request(Repo,Action,Requested) ->
    require(erm_work_sup:allowed(),"Use the unprivileged desktop account"),
    Home = erm_work_worker:home(Repo),
    Result = erm_work_os:lock(path(Home,<<"start.lock">>),fun() ->
        _ = erm_work_trust:observe(Repo),
        erm_work_os:checkpoint(),
        set(Home,Action,Requested,status(Home))
    end),
    case Result of
        wait -> await(Home,Requested,100);
        Reply -> Reply
    end.

set(Home,<<"stop">>,undefined,S) ->
    %% Persist first. An ERM restart must not undo an intentional pause.
    ok = erm_work_os:atomic_write(path(Home,<<"policy">>),<<"off">>),
    case {erm_work_worker:owner(Home),erm_work_worker:owns_queue(Home)} of
        {{ok,Owner},true} ->
            ok = erm_work_os:atomic_write(path(Home,<<"stop">>),Owner),
            public(S#{<<"state">>=> <<"stopping">>});
        _ -> public(S)
    end;
set(Home,<<"start">>,Requested,#{<<"state">>:= <<"stopped">>}) ->
    require(not erm_work_worker:owns_queue(Home),"Worker is starting or draining. Check worker status."),
    Setting = case Requested of undefined -> <<"default">>; _ -> Requested end,
    require(lists:member(Setting,[<<"default">>,<<"eunit">>,<<"compile">>,<<"check">>]),
            "Invalid worker profile"),
    ok = erm_work_os:atomic_write(path(Home,<<"policy">>),Setting),
    wait;
set(_,<<"start">>,Requested,S) -> running(S,Requested).

running(S,Requested) ->
    require(maps:get(<<"state">>,S) =:= <<"running">>,"Worker is draining. Wait until stopped."),
    require(maps:get(<<"host">>,S,undefined) =:= <<"erm_sup">>,
            "Legacy worker active. Drain it with erm work worker stop before enabling ERM verification."),
    require(Requested =:= undefined orelse Requested =:= maps:get(<<"profile">>,S),
            "Profile differs. Use erm work worker stop and wait until stopped before changing it."),
    public(S).

await(_,_,0) ->
    throw({work_error,<<"Verification enabled but no ERM worker responded. Check the desktop release, erm-user.service and repository trust.">>});
await(Home,Requested,N) ->
    erm_work_os:checkpoint(),
    case status(Home) of
        #{<<"state">>:= <<"stopped">>} -> timer:sleep(50),await(Home,Requested,N-1);
        S -> running(S,Requested)
    end.
