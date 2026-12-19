%% Read-only discovery. A stable observation is not a routing decision.
%% Keep only filenames, identities and digests between polls. The inbox owns persistence.
-module(erm_work_watch).
-include_lib("kernel/include/file.hrl").
-export([interval/0,directory/0, scan/2, once/2, once/3, survey/2, filename_token/1]).
-import(erm_work_os, [require/2]).

-define(MAX_FILE, 16 bsl 20).
-define(MAX_NAMES, 8192).
-define(MAX_STATS, 512).

interval() -> limit("ERM_WORK_POLL_MS",350,200,5000).

directory() ->
    Dir = case os:getenv("ERM_WORK_DOWNLOADS", "") of
        "" ->
            Home = unicode:characters_to_binary(os:getenv("HOME", "")),
            require(filename:pathtype(Home) =:= absolute, "Expected an absolute HOME"),
            case os:getenv("XDG_DOWNLOAD_DIR", "") of
                "" -> user_dirs(Home);
                X -> expand_home(unicode:characters_to_binary(X), Home)
            end;
        D -> unicode:characters_to_binary(D)
    end,
    require(filename:pathtype(Dir) =:= absolute, "Expected an absolute Downloads directory"),
    filename:absname(Dir).

%% The freedesktop file is data. Read a quoted literal, never source it.
user_dirs(Home) ->
    Config = case os:getenv("XDG_CONFIG_HOME", "") of
        [$/|_] = P -> unicode:characters_to_binary(P);
        _ -> filename:join(Home, <<".config">>)
    end,
    Path = filename:join(Config, <<"user-dirs.dirs">>),
    Default = filename:join(Home, <<"Downloads">>),
    case file:read_link_info(Path) of
        {ok, #file_info{type = regular, size = N}} when N =< 65536 ->
            case file:read_file(Path) of
                {ok, Bin} when byte_size(Bin) =< 65536 ->
                    Pattern = <<"^[ \\t]*XDG_DOWNLOAD_DIR=\"([^\"\\r\\n]+)\"[ \\t]*\\r?$">>,
                    case re:run(Bin, Pattern, [multiline, {capture,[1],binary}]) of
                        {match,[Value]} ->
                            case expand_home(Value, Home) of
                                <<"/",_/binary>> = Abs -> Abs;
                                _ -> Default
                            end;
                        _ -> Default
                    end;
                _ -> Default
            end;
        _ -> Default
    end.

expand_home(<<"$HOME/", Tail/binary>>, Home) -> <<Home/binary,"/",Tail/binary>>;
expand_home(<<"${HOME}/", Tail/binary>>, Home) -> <<Home/binary,"/",Tail/binary>>;
expand_home(Value, _) -> Value.

%% The token itself is always lowercase. A browser may add a copy number
%% or capitalize the extension. Reject ambiguous token-like spellings.
filename_token(Name) when is_list(Name) -> filename_token(unicode:characters_to_binary(Name));
filename_token(Name) when is_binary(Name) ->
    Pattern = <<"\\Aerm-([a-f0-9]{32})(?: ?\\([0-9]+\\))?\\.(?i:patch|diff)\\z">>,
    case re:run(Name, Pattern, [{capture,[1],binary}]) of
        {match,[Token]} -> {ok,Token};
        nomatch ->
            case re:run(Name, <<"\\Aerm-(?:[a-f0-9]{8}|[a-z0-9]{28,})">>, [caseless,{capture,none}]) of
                match -> invalid;
                nomatch -> none
            end
    end;
filename_token(_) -> invalid.

limit(Name, Default, Min, Max) ->
    try list_to_integer(os:getenv(Name,"")) of
        N when N >= Min, N =< Max -> N;
        _ -> Default
    catch error:badarg -> Default end.

%% A one-shot scan needs only one quiet interval, regardless of the number
%% of files. First retain digest samples, then hand off bounded payload batches.
once(Path, OnBatch) ->
    once(Path,fun(_,_,_,A) -> A end,fun(Batch,_) -> OnBatch(Batch) end).

%% Summarize routing evidence for the entire observation before any payload
%% batch can change the ledger. Keep only small identities between reads.
once(Path, Summarize, OnBatch) ->
    case directory_files(Path) of
        unavailable -> [];
        {{Dir,_,_}=Identity, Names} ->
            {Uid,Samples,Summary} = survey(Dir,Names,Summarize),
            case Samples of [] -> []; _ ->
                timer:sleep(600),
                case directory_id(Dir) of
                    Identity -> batches(Dir,Uid,Samples,fun(B) -> OnBatch(B,Summary) end,[]);
                    _ -> []
                end
            end
    end.

survey(Path,Summarize) ->
    case directory_files(Path) of
        unavailable -> throw({work_error,<<"Downloads unavailable during routing">>});
        {{Dir,_,_}=Identity,Names} ->
            {_,_,Summary} = survey(Dir,Names,Summarize),
            require(directory_id(Dir) =:= Identity,"Downloads changed during routing"),
            Summary
    end.

survey(Dir,Names,Summarize) ->
    Uid = erm_work_os:uid(),
    {Rev,Summary} = lists:foldl(fun(Name,Acc) ->
        sample(Dir,Name,Uid,Summarize,Acc)
    end,{[],#{}},Names),
    {Uid,lists:reverse(Rev),Summary}.

sample(Dir,Name,Uid,Summarize,{Rows,Summary}=Acc) ->
    Path = filename:join(Dir,Name),
    case stamp(file:read_link_info(Path,[{time,posix}]),Uid) of
        invalid -> Acc;
        Meta ->
            case read_stable(Path,Uid,Meta) of
                skip -> Acc;
                {ok,Data} ->
                    Hash = erm_work_os:digest(Data),
                    {[{Name,Meta,Hash}|Rows],Summarize(Name,Hash,Data,Summary)}
            end
    end.

batches(_,_,[],_,Results) -> lists:reverse(Results);
batches(Dir,Uid,Samples,OnBatch,Results) ->
    {Batch,Rest} = take(Samples,slots(),budget(),[]),
    Entries = lists:filtermap(fun({Name,Meta,Hash}) ->
        Path = filename:join(Dir,Name),
        case read_stable(Path,Uid,Meta) of
            {ok,Data} ->
                case erm_work_os:digest(Data) of
                    Hash -> {true,entry(Path,Name,Data,Hash)};
                    _ -> false
                end;
            skip -> false
        end
    end,Batch),
    Next = case Entries of [] -> Results; _ -> [OnBatch(Entries)|Results] end,
    batches(Dir,Uid,Rest,OnBatch,Next).

take([{_,{Size,_,_,_,_},_}=S|Rest],Slots,Bytes,Acc) when Slots > 0, Bytes >= Size ->
    take(Rest,Slots-1,Bytes-Size,[S|Acc]);
take(Rest,_,_,Acc) -> {lists:reverse(Acc),Rest}.

slots() -> limit("ERM_WORK_SCAN_LIMIT",64,1,256).
budget() -> limit("ERM_WORK_SCAN_MIB",32,16,128) bsl 20.

scan(Path, Prev) ->
    case directory_files(Path) of
        {Identity,Names} ->
            Prior = case Prev of #{dir:=Identity} -> Prev; _ -> #{} end,
            observe(Identity,Names,Prior);
        unavailable -> {[],#{}}
    end.

directory_files(Path) ->
    Dir = filename:absname(unicode:characters_to_binary(Path)),
    case directory_id(Dir) of
        unavailable -> unavailable;
        Identity ->
            case file:list_dir(Dir) of
                {ok,Names} ->
                    {ok,Ext} = re:compile(<<"\\.(patch|diff)\\z">>,[caseless]),
                    {ok,Reject} = re:compile(<<"[\\x00-\\x1f\\x7f]|\\.(part|tmp|crdownload|download)\\.">>,
                                             [caseless]),
                    Files = lists:sort([N || S <- Names, N <- [unicode:characters_to_binary(S)],
                                           is_binary(N), candidate(N,Ext,Reject)]),
                    {Identity,Files};
                _ -> unavailable
            end
    end.

directory_id(Dir) ->
    case file:read_link_info(Dir) of
        {ok,#file_info{type=directory,major_device=Dev,inode=Inode}} ->
            try erm_work_os:realpath(Dir) of
                Dir -> {Dir,Dev,Inode};
                _ -> unavailable
            catch throw:{work_error,_} -> unavailable; error:_ -> unavailable end;
        _ -> unavailable
    end.

candidate(<<".",_/binary>>,_,_) -> false;
candidate(Name,Ext,Reject) ->
    re:run(Name,Ext,[{capture,none}]) =:= match andalso
        re:run(Name,Reject,[{capture,none}]) =:= nomatch.

%% Keep arrivals in a queue until a read slot is actually available. In v1
%% a full confirmation batch marked new names "known" without inspecting
%% them, so the next poll could leave them behind the entire old directory.
observe({Dir,_,_}=Identity, Files, Prior) ->
    Uid = erm_work_os:uid(),
    Slots = slots(),
    Pending = maps:get(pending,Prior,[]),
    Before = maps:from_list([{N,{Meta,H}} || {N,Meta,H} <- Pending]),
    First = lists:reverse([N || {N,_,_} <- Pending]),
    Cursor = maps:get(cursor,Prior,<<>>),
    Previous = maps:get(names,Prior,#{}),
    Current = maps:from_keys(Files,true),
    Fresh = [N || N <- Files,not is_map_key(N,Previous),not is_map_key(N,Before)],
    %% The first scan of a large folder should try recent downloads first.
    %% Timestamps only affect latency. They never identify an export.
    Ordered = prioritize(Fresh,Dir,Slots),
    Carry = [N || N <- maps:get(arrivals,Prior,[]),is_map_key(N,Current),is_map_key(N,Previous)],
    Wait = [N || N <- maps:get(waiting,Prior,[]),is_map_key(N,Current),is_map_key(N,Previous)],
    {Ready,Blocked} = lists:partition(fun(N) ->
        P = filename:join(Dir,N),
        stamp(file:read_link_info(P,[{time,posix}]),Uid) =/= invalid andalso not partial(P)
    end,Wait),
    Arrivals = Ordered ++ Ready ++ Carry,
    Start = #{seen=>maps:with(Files,maps:get(seen,Prior,#{})),pending=>[],entries=>[],
              waiting=>[],bytes=>budget(),slots=>Slots,cursor=>Cursor},
    %% A single batch can exhaust the byte or count budget. Never advance
    %% past an unobserved entry, including one waiting for confirmation.
    {Checked,Unconfirmed} = visit(First,Dir,Uid,Before,Start,length(First)),
    {Hot,Remaining} = visit(Arrivals,Dir,Uid,Before,Checked,?MAX_STATS),
    Next = case Remaining of
        [] ->
            {Earlier,Later} = lists:splitwith(fun(N) -> N =< Cursor end, Files),
            Skip = maps:from_keys(First ++ Arrivals ++ Blocked,true),
            Cold = [N || N <- Later ++ Earlier,not is_map_key(N,Skip)],
            {A,_} = visit(Cold,Dir,Uid,Before,Hot#{cursor:=Cursor},?MAX_STATS),
            A;
        _ -> Hot
    end,
    Waiting = lists:sublist(maps:get(waiting,Next) ++ Blocked,128),
    Deferred = [{N,M,H} || N <- Unconfirmed,{M,H} <- [maps:get(N,Before)]],
    %% The directory inventory remains separate from the bounded digest
    %% cache. Even above the cache limit new filenames retain priority.
    Seen = case map_size(maps:get(seen,Next)) > ?MAX_NAMES of
        true -> #{};
        false -> maps:get(seen,Next)
    end,
    State = #{dir=>Identity,names=>Current,seen=>Seen,arrivals=>Remaining,
              waiting=>Waiting,cursor=>maps:get(cursor,Next),
              pending=>maps:get(pending,Next) ++ lists:reverse(Deferred)},
    {lists:reverse(maps:get(entries,Next)),State}.

prioritize(Files,_,Slots) when length(Files) =< Slots -> Files;
prioritize(Files,Dir,_) ->
    Key = fun(N) ->
        case file:read_link_info(filename:join(Dir,N),[{time,posix}]) of
            {ok,#file_info{mtime=Time,ctime=Change,inode=Ino}} ->
                Token = case N of
                    <<"erm-",_/binary>> -> case filename_token(N) of {ok,_} -> 0; _ -> 1 end;
                    _ -> 1
                end,
                {-Time,Token,-Change,-Ino,N};
            _ -> {0,1,0,0,N}
        end
    end,
    [N || {_,_,_,_,N} <- lists:sort(lists:map(Key,Files))].

visit([],_,_,_,Acc,_) -> {Acc,[]};
visit(Names,_,_,_,#{slots:=S,bytes:=B}=Acc,N) when S=:=0; B=:=0; N=:=0 -> {Acc,Names};
visit([Name|Rest]=Names,Dir,Uid,Before,Acc,N) ->
    case inspect(Dir,Name,Uid,Before,Acc) of
        full -> {Acc#{bytes:=0},Names};
        A -> visit(Rest,Dir,Uid,Before,A,N-1)
    end.

entry(Path,Name,Data,Hash) -> #{path=>Path,name=>Name,data=>Data,digest=>Hash}.

inspect(Dir,Name,Uid,Before,Acc=#{seen:=Seen,bytes:=Budget,slots:=Slots}) ->
    Path = filename:join(Dir,Name),
    A = case maps:is_key(Name,Before) of true -> Acc; false -> Acc#{cursor:=Name} end,
    Info = file:read_link_info(Path,[{time,posix}]),
    case stamp(Info,Uid) of
        invalid ->
            case Info of
                {ok,#file_info{type=regular,size=0,uid=Uid}} -> waiting(Name,A);
                _ -> A#{seen:=maps:remove(Name,Seen)}
            end;
        {Size,_,_,_,_}=Meta ->
            case maps:get(Name,Seen,undefined) of
                {Meta,_,settled} -> A;
                _ when Size > Budget -> full;
                Last ->
                    case read_stable(Path,Uid,Meta) of
                        skip -> waiting(Name,A);
                        {ok,Data} ->
                            Next = A#{slots:=Slots-1,bytes:=Budget-Size,seen:=maps:remove(Name,Seen)},
                            record(Path,Name,Data,Meta,maps:get(Name,Before,Last),Next)
                    end
            end
    end.

waiting(Name,Acc=#{seen:=Seen,waiting:=W}) ->
    Acc#{seen:=maps:remove(Name,Seen),waiting:=[Name|W]}.

%% POSIX timestamps here have one-second resolution. Rehash an emitted file
%% until a later tick rules out a same-size, same-inode overwrite in that second.
record(Path,Name,Data,Meta={_,_,_,_,Ctime},Last,Next=#{seen:=Seen}) ->
    Hash = erm_work_os:digest(Data),
    Phase = case erlang:system_time(second) > Ctime of
        true -> settled;
        false -> fresh
    end,
    Confirmed = Next#{seen:=Seen#{Name=>{Meta,Hash,Phase}}},
    case Last of
        {Meta,Hash,fresh} -> Confirmed;
        {Meta,Hash} ->
            Entry = entry(Path,Name,Data,Hash),
            Confirmed#{entries:=[Entry|maps:get(entries,Next)]};
        _ ->
            Next#{pending:=[{Name,Meta,Hash}|maps:get(pending,Next)]}
    end.

stamp({ok,#file_info{type=regular,uid=Uid,size=Size,major_device=Dev,
                      inode=Inode,mtime=Mtime,ctime=Ctime}},Uid)
  when Size > 0, Size =< ?MAX_FILE ->
    {Size,Dev,Inode,Mtime,Ctime};
stamp(_,_) -> invalid.

partial(Path) ->
    lists:any(fun(Suffix) ->
        file:read_link_info(<<Path/binary,Suffix/binary>>) =/= {error,enoent}
    end, [<<".part">>,<<".crdownload">>,<<".download">>]).

read_stable(Path,Uid,Meta={Size,_,_,_,_}) ->
    case partial(Path) of
        true -> skip;
        false ->
            case stamp(file:read_link_info(Path,[{time,posix}]),Uid) =:= Meta andalso
                 file:open(Path,[read,raw,binary]) of
                {ok,F} ->
                    try
                        Meta = stamp(file:read_file_info(F,[{time,posix}]),Uid),
                        {ok,Bytes} = file:read(F,Size+1),
                        Size = byte_size(Bytes),
                        Meta = stamp(file:read_file_info(F,[{time,posix}]),Uid),
                        Meta = stamp(file:read_link_info(Path,[{time,posix}]),Uid),
                        false = partial(Path),
                        {ok,Bytes}
                    catch error:{badmatch,_} -> skip
                    after file:close(F) end;
                _ -> skip
            end
    end.
