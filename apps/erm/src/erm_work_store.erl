%% One versioned, atomic snapshot per Git common directory. Each transition
%% and its evidence are committed together while holding the repository lock.
-module(erm_work_store).
-include_lib("kernel/include/file.hrl").
-import(erm_work_os,[require/2]).
-export([with/3, path/1, save/1, event/4, change/4, reserve/5, reserve/6, resolve/2, ref/4,
         finish/2, findings/1, inbox/1, outbox/1, merge_history/1]).

with(Cwd, ViaRegistry, Fun) ->
    Repo = erm_work_os:realpath(erm_work_git:git(Cwd, ["rev-parse","--show-toplevel"])),
    Home = filename:join(erm_work_git:common(Repo), <<"erm-work">>),
    erm_work_os:mkdir(Home),
    Timeout = maps:get(lock_timeout_ms,erm_work_pool:settings(Home)),
    erm_work_os:lock(filename:join(Home, <<"native.lock">>), Timeout, fun() ->
        Main = erm_work_git:oid(Repo, <<"refs/heads/main">>),
        require(Main =/= <<>>, "This workflow requires a local main branch"),
        Context = #{repo=>Repo, home=>Home, main=>Main, via_registry=>ViaRegistry},
        Fun(load(Context))
    end).

path(#{home:=Dir}) -> filename:join(Dir, <<"ledger.etf">>).

%% Do not mix writers. Never modify a database made by the previous release.
legacy(#{home:=Dir}) ->
    Db = filename:join(Dir, <<"ledger.sqlite">>),
    lists:foreach(fun(Suffix) ->
        case file:read_link_info(<<Db/binary,Suffix/binary>>) of
            {error,enoent} -> ok;
            {ok,#file_info{type=regular,size=0}} -> ok;
            _ -> require(false, "Legacy SQLite journal present. Close the old Workbench and checkpoint its ledger before continuing.")
        end
    end, [<<"-wal">>,<<"-journal">>]),
    case file:read_link_info(Db) of
        {error,enoent} -> {Db,none};
        {ok,#file_info{type=regular}} ->
            {ok,Bytes} = file:read_file(Db),
            {Db,erm_work_os:digest(Bytes)};
        _ -> require(false, "Invalid legacy Workbench database")
    end.

load(Context) ->
    {Db,Stamp} = legacy(Context),
    case file:read_link_info(path(Context)) of
        {error,enoent} ->
            Rows = case Stamp of
                none -> #{items=>[],events=>[],exports=>[],learning=>[],inbox=>[]};
                _ ->
                    Imported = erm_work_legacy:read(Db),
                    Newest = lists:sort(fun(A,B) ->
                        maps:get(<<"updated">>, A) >= maps:get(<<"updated">>, B)
                    end, maps:get(items,Imported)),
                    Imported#{items:=Newest}
            end,
            save(maps:merge(Context, Rows#{legacy=>Stamp}));
        {ok,#file_info{type=regular}=Info} ->
            Rows = snapshot(path(Context),Info),
            require(maps:get(legacy,Rows) =:= Stamp,
                    "Legacy ledger changed after migration. Stop old Workbench writers and reconcile both ledgers."),
            maps:merge(Rows,Context);
        _ -> require(false,"Cannot open native Workbench ledger")
    end.

%% Review runs both under the ledger lock and in a leased worker. Read one
%% atomic snapshot without re-entering the lock or creating a repository.
merge_history(Home) ->
    Uid = erm_work_os:uid(),
    {ok,#file_info{type=directory,uid=Uid,mode=M}} = file:read_link_info(Home),
    true = M band 8#077 =:= 0,
    File = path(#{home=>Home}),
    {ok,#file_info{type=regular}=Info} = file:read_link_info(File),
    maps:with([items,learning],snapshot(File,Info)).

snapshot(File,#file_info{uid=Uid,mode=Mode}) ->
    require(Uid =:= erm_work_os:uid() andalso Mode band 8#077 =:= 0,
            "Unsafe native Workbench ledger permissions"),
    {ok,Bytes} = file:read_file(File),
    decode(Bytes).

decode(<<"ERMW",1,Hash:32/binary,Payload/binary>>) ->
    require(crypto:hash(sha256,Payload) =:= Hash, "Workbench ledger checksum failed"),
    try binary_to_term(Payload,[safe]) of
        #{items:=I,events:=E,exports:=X,learning:=L,inbox:=B,legacy:=_}=S
          when is_list(I),is_list(E),is_list(X),is_list(L),is_list(B) -> S;
        _ -> require(false,"Unexpected Workbench ledger format")
    catch error:badarg -> require(false,"Unreadable Workbench ledger") end;
decode(_) -> require(false,"Unsupported Workbench ledger version").

save(S=#{legacy:=Stamp}) ->
    require(element(2,legacy(S)) =:= Stamp, "Legacy ledger changed during this operation"),
    Data = term_to_binary(maps:with([items,events,exports,learning,inbox,legacy],S)),
    ok = erm_work_os:atomic_write(path(S), [<<"ERMW",1>>,crypto:hash(sha256,Data),Data]),
    S.

event(S=#{events:=Events}, Id, Action, Details) ->
    Seq = case Events of [] -> 1; _ -> maps:get(<<"seq">>,lists:last(Events))+1 end,
    E = #{<<"seq">>=>Seq,<<"at">>=>erlang:system_time(second),<<"item">>=>Id,
          <<"action">>=>Action,<<"detail">>=>iolist_to_binary(json:encode(Details))},
    S#{events:=Events++[E]}.

change(S=#{items:=Items}, Item=#{<<"id">>:=Id}, Action, Fields) ->
    Updates = Fields#{<<"updated">>=>erlang:system_time(nanosecond)},
    New = maps:merge(Item,Updates),
    Others = [R || R <- Items, maps:get(<<"id">>,R) =/= Id],
    {save(event(S#{items:=[New|Others]},Id,Action,Updates)), New}.

reserve(S,Intent,Scope,Security,Parent) ->
    reserve(S,Intent,Scope,Security,Parent,#{}).

reserve(S=#{repo:=Repo,main:=Base}, Intent, Scope, Security, Parent, Request) ->
    Id = erm_work_os:key(),
    [<<"apps/",App/binary>>|_] = erm_work_git:scope_paths(Scope),
    Dir = filename:join(erm_work_os:state(),<<"erm/worktrees">>),
    erm_work_os:mkdir(Dir),
    Root = erm_work_os:realpath(Dir),
    require(not lists:prefix(filename:split(Repo),filename:split(Root)),
            "Keep Workbench worktrees outside the repository"),
    Name = <<App/binary,"-",(binary:part(Id,0,12))/binary>>,
    Path = filename:join(Root,Name),
    Branch = <<"erm/",Name/binary>>,
    Defaults = maps:from_keys([<<"token">>,<<"patch">>,<<"candidate">>,<<"profile">>,
                               <<"onto">>,<<"integration">>,<<"deployed">>],null),
    Item = (maps:merge(Defaults,Request))#{<<"id">>=>Id, <<"intent">>=>Intent, <<"title">>=>erm_work_info:display(Intent,80),
                     <<"aliases">>=><<"[]">>, <<"modules">>=><<"[]">>, <<"scope">>=>Scope,
                     <<"branch">>=>Branch, <<"path">>=>Path, <<"state">>=><<"creating">>,
                     <<"base">>=>Base, <<"security">>=>Security, <<"parent">>=>Parent},
    change(S,Item,<<"reserved">>,maps:with([<<"base">>,<<"path">>,<<"branch">>,<<"request_id">>,<<"request_digest">>],Item)).

resolve(#{repo:=Repo,items:=Items}, null) ->
    case [I || I=#{<<"path">>:=P} <- Items, P =:= Repo] of
        [] ->
            require(erm_work_git:git(Repo,["branch","--show-current"]) =:= <<"main">>,
                    "Specify the item or enter its managed worktree"),
            unique(Items);
        Matched -> unique(Matched)
    end;
resolve(#{items:=Items}, Query) ->
    require(string:trim(Query) =/= <<>>, "Empty work selector"),
    case [I || I=#{<<"id">>:=Id} <- Items, Id =:= Query] of
        [] ->
            Q = string:casefold(Query),
            unique([I || I <- Items, lists:any(fun(K) ->
                string:casefold(maps:get(K,I)) =:= Q
            end,[<<"intent">>,<<"title">>,<<"branch">>])]);
        IDs -> unique(IDs)
    end.

unique([Item]) -> Item;
unique(Items) ->
    Names = [maps:get(<<"title">>,I) || I <- lists:sublist(Items,8)],
    require(false, ["Use the exact request, title, ID or managed worktree. Matches ",
                    lists:join(", ",Names)]).

ref(#{repo:=Repo},#{<<"id">>:=Id},Kind,Sha) ->
    erm_work_git:git(Repo,["update-ref",<<"refs/erm/",Kind/binary,"/",Id/binary,"/",Sha/binary>>,Sha]).

finish(S=#{learning:=Jobs}, I=#{<<"id">>:=Id,<<"integration">>:=Head}) ->
    Job = #{<<"head">>=>Head,<<"item">>=>Id,<<"receipt">>=>null},
    New = case [J || J <- Jobs, maps:get(<<"item">>,J) =:= Id orelse maps:get(<<"head">>,J) =:= Head] of
        [] -> [Job|Jobs];
        [#{<<"head">>:=Head,<<"item">>:=Id}] -> Jobs;
        _ -> require(false,"Conflicting learning job")
    end,
    change(S#{learning:=New},I,<<"integrated">>,#{<<"state">>=><<"pending_learning">>}).

inbox(#{inbox:=Rows}) ->
    [maps:with([<<"name">>,<<"digest">>,<<"reason">>],R) ||
        R=#{<<"token">>:=null,<<"dismissed">>:=null} <- lists:reverse(Rows)].

outbox(#{items:=Items,learning:=Jobs}) ->
    [#{<<"title">>=>Title,<<"head">>=>Head,<<"receipt">>=>Receipt}
     || #{<<"id">>:=Id,<<"title">>:=Title} <- Items,
        #{<<"item">>:=Uid,<<"head">>:=Head,<<"receipt">>:=Receipt} <- Jobs, Uid =:= Id].

findings(S=#{repo:=Repo,home:=Home,items:=Items,exports:=Exports}) ->
    Trees = erm_work_git:worktrees(Repo),
    Branches = binary:split(erm_work_git:git(Repo,
        ["for-each-ref","--format=%(refname:strip=2)","refs/heads/erm/"]),<<"\n">>,[global]),
    Paths = [maps:get(<<"path">>,I) || I <- Items],
    Managed = [maps:get(<<"branch">>,I) || I <- Items],
    Archives = [maps:get(<<"archive">>,E) || E <- Exports],
    {ok,Names} = file:list_dir(Home),
    Files = [filename:join(Home,unicode:characters_to_binary(N)) || N <- Names,lists:suffix(".tar.gz",N)],
    [<<"Unregistered branch ",B/binary>> || B <- Branches -- Managed,B =/= <<>>] ++
    [<<"Unmanaged worktree ",P/binary>> || {P,B} <- maps:to_list(Trees), B =/= <<"main">>,
                                          not lists:member(P,Paths)] ++
    lists:flatmap(fun(I) -> inspect(S,I,Trees,Branches) end,Items) ++
    [<<"Missing export ",P/binary>> || P <- Archives, not filelib:is_regular(P)] ++
    [<<"Interrupted export ",P/binary>> || P <- Files -- Archives] ++
    [<<"Unassigned patch ",N/binary>> || #{<<"name">>:=N} <- inbox(S)].

inspect(#{repo:=Repo,main:=Main,learning:=Jobs},I,Trees,Branches) ->
    erm_work_os:checkpoint(),
    #{<<"title">>:=Title,<<"state">>:=State,<<"path">>:=Path,<<"branch">>:=B,
      <<"base">>:=Base,<<"candidate">>:=Candidate,<<"id">>:=Id,<<"integration">>:=Head} = I,
    Merged = lists:member(State,[<<"pending_learning">>,<<"pending_deployment">>,<<"completed">>,<<"retired">>]),
    Active = State =/= <<"retired">>,
    Present = maps:get(Path,Trees,undefined) =:= B andalso filelib:is_dir(Path),
    Expected = case Merged orelse erm_work_recheck:origin(I) =:= <<"queued">> orelse lists:member(State,[<<"accepted">>,<<"queued">>,<<"integrating">>]) of
        true -> [Candidate];
        false when State =:= <<"superseded">>; State =:= <<"abandoned">> -> [Base,Candidate];
        false -> [Base]
    end,
    Issues = [
        {lists:member(State,[<<"creating">>,<<"accepting">>,<<"integrating">>,<<"verifying">>]),
         "interrupted operation. Run recover"},
        {Merged andalso not lists:any(fun(J)->maps:get(<<"item">>,J)=:=Id end,Jobs),"missing learning job"},
        {Merged andalso element(1,erm_work_git:run(Repo,["merge-base","--is-ancestor",Head,Main])) =/= 0,
         "integration is missing from main"},
        {Active andalso not lists:member(B,Branches),"branch missing"},
        {Active andalso not Present,"missing or mismatched checkout"},
        {Active andalso not lists:member(erm_work_git:oid(Repo,<<"refs/heads/",B/binary>>),Expected),
         "branch moved outside Workbench"},
        {State =:= <<"repair">>,"patch needs correction"}],
    Extra = case Active andalso Present of
        true -> inspect_checkout(Repo,Path);
        false -> []
    end,
    Missing = [[K," object missing"] || K <- [<<"base">>,<<"candidate">>,<<"integration">>],
               Active, maps:get(K,I) =/= null, erm_work_git:oid(Repo,maps:get(K,I)) =:= <<>>],
    [iolist_to_binary([Title," - ",Msg]) || Msg <- [M || {true,M} <- Issues] ++ Extra ++ Missing].

inspect_checkout(Repo,Path) ->
    try
        require(erm_work_git:common(Repo) =:= erm_work_git:common(Path), "Wrong repository"),
        case erm_work_git:git(Path,["--no-optional-locks","status","--porcelain"]) of
            <<>> -> [];
            _ -> ["uncommitted files preserved"]
        end
    catch throw:{work_error,_} -> ["cannot inspect checkout"] end.
