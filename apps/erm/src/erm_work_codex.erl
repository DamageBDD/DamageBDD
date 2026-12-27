%% Keep the agent out of the managed checkout. A session can write only a
%% private copy of its filtered export. The repository never runs Git in it.
-module(erm_work_codex).
-include_lib("kernel/include/file.hrl").
-export([open/2, check/1, submit/1, reset/1, recover/1, browse/3, read_page/3, feedback/2]).
-export([pristine/2]).
-import(erm_work_os,[require/2, mkdir/1, realpath/1, digest/1]).
-import(erm_work_git,[git/2, checked/3, safe_path/2]).

-define(MAX_PATCH, (16 bsl 20)).
-define(PAGE, (16 bsl 10)).
-define(MAX_SOURCE, (4 bsl 20)).

open(Repo,Selector) ->
    guard_files(fun() ->
        {C,Item,Manifest} = trusted(Repo,fun(S) ->
            I = erm_work_store:resolve(S,Selector),
            {Ctx,M} = context(S,I),
            {Ctx,I,M}
        end),
        Parent = root(C),
        mkdir(Parent),
        stage_lock(Parent,fun() ->
            case file:read_link_info(active(Parent)) of
                {error,enoent} -> install(C,Item,Manifest,false);
                _ -> identity(C)
            end
        end),
        C
    end).

%% Explicit operator recovery only, under the session's per-export lease.
%% Never bless a changed directory or silently discard its unsubmitted edits.
recover(#{repo:=Repo,id:=Id,token:=Token,base:=Base,home:=Home,scope:=Scope}) ->
    guard_files(fun() ->
        {C,_,_} = trusted(Repo,fun(S) ->
            I = erm_work_store:resolve(S,Id),
            {Ctx,M} = context(S,I),
            require(maps:with([token,base,home,scope],Ctx) =:=
                    #{token=>Token,base=>Base,home=>Home,scope=>Scope},
                    "The Codex export changed. Reopen the work item."),
            {Ctx,I,M}
        end),
        Parent = root(C),
        stage_lock(Parent,fun() ->
            {Item,Manifest} = current(C,fun(_,I,M) -> {I,M} end),
            require(identity_changed(C),"No workspace identity mismatch. Reconnect instead."),
            install(C,Item,Manifest,recover_identity),
            current(C,fun(_,_,_) -> ok end)
        end),
        ok
    end).

%% Match only the fingerprint error, not an unsafe path, permissions,
%% corrupt marker, stale token or another filesystem error.
identity_changed(C) ->
    try identity(C), false
    catch throw:{work_error,<<"Codex workspace identity changed">>} -> true end.

%% Called before starting app-server and again before sending a turn.
check(Ctx) ->
    guard_files(fun() ->
        current(Ctx,fun(_,_,_) -> ok end),
        identity(Ctx),
        _ = inspect(Ctx),
        ok
    end).

%% Automatic feedback may resume only an existing, unmodified snapshot.
%% Never install, recover or reset it. Compare every byte and executable bit
%% to the same filtered candidate used by install/4, outside the ledger lock.
feedback(Repo,Id) ->
    {C,I,M} = trusted(Repo,fun(S) ->
        true = filelib:is_dir(filename:join(erm_work_os:state(),<<"erm/codex">>)),
        Item = erm_work_store:resolve(S,Id),
        require(erm_work_inbox:from_codex(S,Item),"Expected a Codex patch"),
        {Ctx,Manifest} = context(S,Item),
        {Ctx,erm_work_info:enrich(S,Item),Manifest}
    end),
    Modules = pristine(C,M,maps:get(<<"candidate">>,I)),
    {C,I,Modules}.

%% Check the original bytes even on first dispatch. A pre-existing local
%% edit, interrupted turn or replaced export must never be sent implicitly.
pristine(C,Expected) ->
    M = current(C,fun(_,I,Manifest) ->
        require(I =:= Expected,"The selected work item changed."),
        Manifest
    end),
    pristine(C,M,maps:get(<<"candidate">>,Expected)).

pristine(C,M,Candidate) ->
    identity(C),
    Files = source(C,M,Candidate),
    Seen = inspect(C),
    true = map_size(Seen) =:= map_size(Files),
    maps:foreach(fun(N,{Mode,Oid}) ->
        {Mode,Data} = read(filename:join(maps:get(dir,C),N),maps:get(N,Seen)),
        Oid = blob_id(Data,maps:get(base,C))
    end,Files),
    Seen = inspect(C),
    maps:from_keys([filename:basename(N,<<".erl">>) || N <- maps:keys(Files),
                    filename:extension(N) =:= <<".erl">>],true).

%% A tool argument is a key in the filtered manifest, never a host path,
%% revision or Git argument. Read the pinned input, not mutable scratch.
browse(Ctx=#{repo:=Repo},Tool,Args) when is_map(Args) ->
    Offset = maps:get(<<"offset">>,Args,0),
    require(is_integer(Offset) andalso Offset >= 0,"Invalid offset"),
    guard_files(fun() ->
        {Item,Manifest} = current(Ctx,fun(_,I,M) -> {I,M} end),
        identity(Ctx),
        Files = source(Ctx,Manifest,maps:get(<<"candidate">>,Item,null)),
        browse_page(Tool,Args,Offset,Files,Repo)
    end);
browse(_,_,_) -> require(false,"Invalid snapshot request").

browse_page(<<"erm_list_files">>,Args,Offset,Files,_) ->
    Filter = maps:get(<<"filter">>,Args,<<>>),
    require(is_binary(Filter) andalso byte_size(Filter) =< 1024 andalso
            maps:without([<<"filter">>,<<"offset">>],Args) =:= #{},"Invalid list request"),
    Paths = lists:sort([N || N <- maps:keys(Files), Filter =:= <<>> orelse
                             binary:match(N,Filter) =/= nomatch]),
    require(Offset =< length(Paths),"Invalid offset"),
    {Page,Next} = path_page(lists:nthtail(Offset,Paths),Offset,?PAGE,[]),
    #{paths=>Page,next_offset=>Next};
browse_page(<<"erm_read_file">>,#{<<"path">>:=Path}=Args,Offset,Files,Repo) ->
    require(is_binary(Path) andalso maps:is_key(Path,Files) andalso
            maps:without([<<"path">>,<<"offset">>,<<"find">>],Args) =:= #{},"Unknown snapshot file"),
    {_,Oid} = maps:get(Path,Files),
    Size = binary_to_integer(git(Repo,["cat-file","-s",Oid])),
    require(Offset =< Size andalso Size =< ?MAX_SOURCE,"Invalid offset or file over 4 MiB"),
    Bytes = erm_work_git:raw(Repo,["cat-file","blob",Oid]),
    require(byte_size(Bytes) =:= Size,"Unexpected snapshot file size"),
    read_page(Bytes,Offset,maps:find(<<"find">>,Args));
browse_page(_,_,_,_,_) -> require(false,"Invalid snapshot request").

%% Search and ordinary reads share the same text and cursor checks. Validate
%% the entire blob before returning even a short preview from its beginning.
-spec read_page(binary(), non_neg_integer(), error | {ok,binary()}) -> map().
read_page(Bytes,Offset,Find) ->
    require(is_binary(Bytes) andalso byte_size(Bytes) =< ?MAX_SOURCE,
            "Expected a source file up to 4 MiB"),
    Size = byte_size(Bytes),
    require(is_integer(Offset) andalso Offset >= 0 andalso Offset =< Size,"Invalid offset"),
    require(binary:match(Bytes,<<0>>) =:= nomatch andalso
            is_binary(unicode:characters_to_binary(Bytes)),"Expected UTF-8 text"),
    no_private_key(Bytes),
    require(Offset =:= Size orelse (binary:at(Bytes,Offset) band 16#C0) =/= 16#80,
            "Use the returned byte offset"),
    case Find of
        error ->
            Text = excerpt(Bytes,Offset,?PAGE),
            End = Offset + byte_size(Text),
            #{text=>Text,next_offset=>case End of Size -> null; _ -> End end};
        {ok,Needle} ->
            require(is_binary(Needle) andalso byte_size(Needle) > 0 andalso
                    byte_size(Needle) =< 1024 andalso
                    is_binary(unicode:characters_to_binary(Needle)),"Invalid search text"),
            search(Bytes,binary:compile_pattern(Needle),Offset,32,[]);
        _ -> require(false,"Invalid search option")
    end.

%% Scan one hit at a time. A common single byte can match millions of times.
%% Look ahead once so a full last page still ends with a null cursor.
search(Bytes,_,Offset,_,Acc) when Offset =:= byte_size(Bytes) ->
    #{matches=>lists:reverse(Acc),next_offset=>null};
search(Bytes,Pattern,Offset,Left,Acc) ->
    case binary:match(Bytes,Pattern,[{scope,{Offset,byte_size(Bytes)-Offset}}]) of
        nomatch -> #{matches=>lists:reverse(Acc),next_offset=>null};
        {Pos,_} when Left =:= 0 -> #{matches=>lists:reverse(Acc),next_offset=>Pos};
        {Pos,Len} ->
            Hit = #{offset=>Pos,preview=>excerpt(Bytes,Pos,192)},
            search(Bytes,Pattern,Pos+Len,Left-1,[Hit|Acc])
    end.

excerpt(Bytes,Offset,Limit) ->
    Slice = binary:part(Bytes,Offset,min(Limit,byte_size(Bytes)-Offset)),
    Text = case unicode:characters_to_binary(Slice) of
        {incomplete,Good,_} -> Good;
        {error,_,_} -> require(false,"Use the returned byte offset");
        Good -> Good
    end,
    binary:copy(Text).

path_page([],_,_,Acc) -> {lists:reverse(Acc),null};
path_page([N|Rest],K,Left,Acc) when Left >= byte_size(N)+1 ->
    path_page(Rest,K+1,Left-byte_size(N)-1,[N|Acc]);
path_page(_,_,_,[]) -> require(false,"Snapshot path too long");
path_page(_,K,_,Acc) -> {lists:reverse(Acc),K}.

%% Only after stopping an interrupted agent. A future successful turn must
%% never implicitly submit leftover edits from a cancelled or failed turn.
reset(Ctx) ->
    guard_files(fun() ->
        Parent = root(Ctx),
        stage_lock(Parent,fun() ->
            {Item,Manifest} = current(Ctx,fun(_,I,M) -> {I,M} end),
            identity(Ctx),
            install(Ctx,Item,Manifest,true)
        end)
    end).

submit(Ctx=#{id:=Id,repo:=Repo,base:=Base,token:=Token,home:=Home}) ->
    %% Reject stale bindings outright. A bad working copy only holds this
    %% submission. It never invalidates an earlier verified candidate.
    {Item,Manifest} = current(Ctx,fun(_,I,M) -> {I,M} end),
    try guard_files(fun() ->
        identity(Ctx),
        Files = source(Ctx,Manifest,null),
        Diff = erm_work_git:private_dir(Home,fun(Tmp) -> build(Ctx,Files,Tmp) end),
        identity(Ctx),
        current(Ctx,fun(S,Now,_) ->
            erm_work_os:checkpoint(),
            case maps:get(pilot,Ctx,undefined) of
                undefined -> ok;
                Pilot -> erm_work_pilot_codex:check(S,Pilot)
            end,
            case maps:get(expected_report,Ctx,undefined) of
                undefined -> ok;
                Expected ->
                    Row = Now#{<<"repository">>=>Repo,<<"main_head">>=>maps:get(main,S)},
                    require(maps:with(maps:keys(Expected),Row) =:= Expected,
                            "Report became stale. No changes submitted.")
            end,
            require(maps:get(<<"candidate">>,Now) =:= maps:get(<<"candidate">>,Item),
                    "Candidate changed during submission"),
            case Diff of
                none ->
                    require(maps:get(<<"candidate">>,Now) =:= null,
                            "All edits were reverted in Codex. The prior Workbench candidate is still active."),
                    #{<<"status">>=><<"unchanged">>,<<"id">>=>Id};
                {Tree,Body} ->
                    require(erm_work_git:oid(Repo,Base) =:= Base,"Missing pinned base"),
                    Patch = <<"X-ERM-Export: ",Token/binary,"\nX-ERM-Base: ",Base/binary,
                              "\n\n",Body/binary>>,
                    Previous = maps:get(<<"candidate">>,Now),
                    case is_binary(Previous) andalso Tree =:= erm_work_git:git(Repo,
                            ["rev-parse",<<Previous/binary,"^{tree}">>]) of
                        true -> #{<<"status">>=><<"unchanged">>,<<"id">>=>Id,<<"patch">>=>maps:get(<<"patch">>,Now)};
                        false -> erm_work_inbox:codex(S,Now,Patch,Tree,maps:get(revise,Ctx,false))
                    end
            end
        end)
    end) catch
        throw:{work_error,Why} ->
            #{<<"status">>=><<"held">>,<<"id">>=>Id,<<"reason">>=>erm_work_info:display(Why,600)}
    end.

guard_files(Fun) ->
    try Fun()
    catch
        error:{badmatch,{error,Reason}} when is_atom(Reason) ->
            require(false,["Codex workspace error ",file:format_error(Reason)]);
        error:{badmatch,_} -> require(false,"The Codex workspace changed or is unsafe")
    end.

trusted(Repo,Fun) ->
    erm_work_store:with(erm_work_trust:validate(Repo),true,Fun).

current(Ctx=#{repo:=Repo,id:=Id},Fun) ->
    trusted(Repo,fun(S) ->
        Item = erm_work_store:resolve(S,Id),
        {Fresh,M} = context(S,Item),
        Keys = [repo,id,token,home,base,scope,dir,manifest],
        require(maps:with(Keys,Ctx) =:= maps:with(Keys,Fresh),
                "The Codex export has been superseded. Open the new snapshot."),
        Fun(S,Item,M)
    end).

context(#{repo:=Repo,home:=Home,exports:=Rows}=S,
        #{<<"id">>:=Id,<<"state">>:=State,<<"title">>:=Title,<<"base">>:=Base,
          <<"scope">>:=Scope,<<"token">>:=Token}=I) ->
    Editable = [<<"verification_queued">>,<<"auto_verifying">>,<<"review">>,
                <<"checked">>,<<"verified">>],
    require(State =:= <<"exported">> orelse
            (lists:member(State,Editable) andalso erm_work_inbox:codex_bound(S,I)),
            "Choose an exported work item or an open Codex candidate"),
    require(is_binary(Token) andalso re:run(Token,<<"\\A[a-f0-9]{32}\\z">>,[{capture,none}]) =:= match,
            "Invalid export token"),
    Matches = [M || #{<<"token">>:=T,<<"item">>:=K,<<"manifest">>:=M} <- Rows,
                    T =:= Token,K =:= Id],
    require(length(Matches) =:= 1,"Missing or ambiguous Codex export"),
    [Bytes] = Matches,
    M = json:decode(Bytes),
    require(maps:get(<<"base">>,M,null) =:= Base andalso maps:get(<<"scope">>,M,null) =:= Scope
            andalso maps:get(<<"token">>,M,null) =:= Token andalso maps:get(<<"item">>,M,Id) =:= Id
            andalso maps:get(<<"target">>,M,<<"main">>) =:= <<"main">>
            andalso is_map(maps:get(<<"files">>,M,null)),"Export manifest mismatch"),
    Top = filename:join(erm_work_os:state(),<<"erm/codex">>),
    mkdir(Top),
    Canon = realpath(Top),
    require(not lists:prefix(filename:split(Repo),filename:split(Canon)) andalso
            not lists:prefix(filename:split(Home),filename:split(Canon)),
            "Keep Codex workspaces outside the repository"),
    Dir = filename:join([Canon,Token,<<"active">>,<<"workspace">>]),
    {#{repo=>Repo,home=>Home,id=>Id,token=>Token,base=>Base,scope=>Scope,
       intent=>maps:get(<<"intent">>,M),title=>Title,state=>State,dir=>Dir,manifest=>digest(Bytes)},M}.

root(#{dir:=Dir}) -> filename:dirname(filename:dirname(Dir)).
active(Parent) -> filename:join(Parent,<<"active">>).
stage_lock(Parent,Fun) ->
    require(realpath(Parent) =:= Parent,"Unsafe Codex staging path"),
    erm_work_os:lock(filename:join(Parent,<<"stage.lock">>),Fun).

%% The identity witness and all other session metadata stay outside the
%% writable workspace. A reused path cannot silently inherit another chat.
witness(Ctx,Dir) ->
    Uid = erm_work_os:uid(),
    {ok,#file_info{type=directory,uid=Uid,mode=Mode,major_device=Dev,inode=Ino}} =
        file:read_link_info(Dir),
    require(Mode band 8#077 =:= 0,"Codex workspace permissions changed"),
    digest(term_to_binary({maps:with([id,token,base,manifest,home],Ctx),Dev,Ino},[deterministic])).

identity(#{dir:=Dir}=Ctx) ->
    require(realpath(Dir) =:= Dir,"Unsafe Codex workspace path"),
    Marker = filename:join(filename:dirname(Dir),<<"identity">>),
    {ok,#file_info{type=regular,size=64,links=1}} = file:read_link_info(Marker),
    {ok,Hash} = file:read_file(Marker),
    require(witness(Ctx,Dir) =:= Hash,"Codex workspace identity changed").

install(#{repo:=Repo}=Ctx,Item,Manifest,Replace) ->
    Files = source(Ctx,Manifest,maps:get(<<"candidate">>,Item,null)),
    Parent = root(Ctx),
    Active = active(Parent),
    erm_work_git:private_dir(Parent,fun(Tmp) ->
        Scratch = filename:join(Tmp,<<"workspace">>),
        mkdir(Scratch),
        erm_work_git:with_blobs(Repo,fun(Read) ->
            maps:foreach(fun(Name,{Mode,Oid}) ->
                erm_work_os:checkpoint(),
                Path = filename:join(Scratch,Name),
                ok = filelib:ensure_dir(Path),
                Data = Read(Oid),
                no_private_key(Data),
                ok = file:write_file(Path,Data,[exclusive]),
                ok = file:change_mode(Path,case Mode of <<"100755">> -> 8#755; _ -> 8#644 end)
            end,Files)
        end),
        ok = erm_work_os:atomic_write(filename:join(Tmp,<<"identity">>),witness(Ctx,Scratch)),
        case Replace of
            false -> ok = file:rename(Tmp,Active);
            Mode when Mode =:= true; Mode =:= recover_identity ->
                Prefix = case Mode of
                    true -> identity(Ctx), <<"interrupted-">>;
                    recover_identity ->
                        require(identity_changed(Ctx),"Workspace changed again. Reconnect instead."),
                        <<"quarantine-">>
                end,
                Old = filename:join(Parent,<<Prefix/binary,(erm_work_os:key())/binary>>),
                ok = file:rename(Active,Old),
                case file:rename(Tmp,Active) of
                    ok -> ok;
                    Error -> ok = file:rename(Old,Active), ok = Error
                end
        end
    end),
    identity(Ctx).

%% Read the pinned Git blobs, never extract paths out of a downloaded tar.
%% A reset includes only original exported paths and newly added candidate files.
source(#{repo:=Repo,scope:=Scope,base:=Base},#{<<"files">>:=Allowed},Candidate) ->
    Full = listing(Repo,Base,Scope),
    Exported = maps:with(maps:keys(Allowed),Full),
    require(map_size(Allowed)>0 andalso maps:map(fun(_,{_,Oid}) -> Oid end,Exported) =:= Allowed,
            "Exported Git blobs do not match the pinned tree"),
    %% The general export may contain project-local Codex configuration.
    %% Leave it in the base tree but out of both scratch and tool results.
    Original = maps:filter(fun(N,_) -> not codex_config(N) end,Exported),
    require(map_size(Original)>0,"No source files outside .codex in this export"),
    Files = case Candidate of
        null -> Original;
        _ ->
            require(git(Repo,["rev-list","--parents","-1",Candidate]) =:=
                    <<Candidate/binary," ",Base/binary>>,"Unexpected Codex candidate ancestry"),
            Current = listing(Repo,Candidate,Scope),
            %% A hidden file cannot be edited or deleted through the workspace.
            %% Refuse to silently revert a separate change on a repaired candidate.
            Hidden = maps:without(maps:keys(Original),Exported),
            require(maps:with(maps:keys(Hidden),Current) =:= Hidden,
                    "Candidate changed a hidden .codex entry"),
            maps:filter(fun(N,_) -> maps:is_key(N,Original) orelse not maps:is_key(N,Full) end,
                        Current)
    end,
    maps:foreach(fun(N,{Mode,_}) ->
        require(permitted(N,Scope) andalso lists:member(Mode,[<<"100644">>,<<"100755">>]),
                "Unsafe file in the Codex export")
    end,Files),
    Files.

listing(Repo,Commit,Scope) ->
    Raw = erm_work_git:raw(Repo,["ls-tree","-rz","--full-tree",Commit,"--"] ++ erm_work_git:scope_paths(Scope)),
    maps:from_list([begin
        [Meta,N] = binary:split(Row,<<"\t">>),
        [Mode,_,Oid] = binary:split(Meta,<<" ">>,[global]),
        {N,{Mode,Oid}}
    end || Row <- binary:split(Raw,<<0>>,[global,trim])]).

permitted(Name,Scope) ->
    safe_path(Name,Scope) andalso not codex_config(Name).

codex_config(Name) -> lists:member(<<".codex">>,filename:split(Name)).

no_private_key(B) ->
    require(re:run(B,<<"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----">>,[{capture,none}]) =:= nomatch,
            "Private key detected in Codex workspace").

inspect(#{scope:=Scope,dir:=Dir}) ->
    walk(Dir,<<>>,Scope,erm_work_os:uid(),#{}).

walk(Dir,Prefix,Scope,Uid,Acc) ->
    require(realpath(Dir) =:= Dir,"Directory changed while inspecting Codex files"),
    {ok,Names} = file:list_dir_all(Dir),
    lists:foldl(fun(Name,Files) ->
        erm_work_os:checkpoint(),
        N = unicode:characters_to_binary(Name),
        require(is_binary(N),"Invalid filename encoding"),
        Rel = case Prefix of <<>> -> N; _ -> filename:join(Prefix,N) end,
        Path = filename:join(Dir,N),
        {ok,Info} = file:read_link_info(Path,[{time,posix}]),
        case Info of
            #file_info{type=directory,uid=Uid} ->
                require(Rel =:= <<"apps">> orelse Rel =:= Scope orelse permitted(<<Rel/binary,"/_">>,Scope),
                        "Directory outside the Codex snapshot scope"),
                walk(Path,Rel,Scope,Uid,Files);
            #file_info{type=regular,uid=Uid,links=1,size=Size,mode=Mode} ->
                require(permitted(Rel,Scope) andalso Size =< 512 bsl 20 andalso Mode band 8#7000 =:= 0,
                        "Unsafe or out-of-scope file in the Codex workspace"),
                Files#{Rel=>stamp(Info)};
            _ -> require(false,"Links and special files are not allowed in Codex workspaces")
        end
    end,Acc,Names).

stamp(#file_info{type=regular,links=1,major_device=D,inode=I,size=S,mode=M,mtime=T,ctime=C}) ->
    {D,I,S,M,T,C};
stamp(_) -> invalid.

read(Path,Expected={_,_,Size,Mode,_,_}) ->
    require(realpath(Path) =:= Path,"Codex workspace path changed"),
    {ok,F} = file:open(Path,[raw,binary,read]),
    try
        {ok,Before} = file:read_file_info(F,[{time,posix}]),
        Expected = stamp(Before),
        Bytes = case file:read(F,Size+1) of eof -> <<>>; {ok,B} -> B end,
        Size = byte_size(Bytes),
        {ok,After} = file:read_file_info(F,[{time,posix}]),
        Expected = stamp(After),
        {case Mode band 8#111 of 0 -> <<"100644">>; _ -> <<"100755">> end,Bytes}
    after file:close(F) end.

blob_id(Data,Base) ->
    Algo = case byte_size(Base) of 40 -> sha; 64 -> sha256 end,
    Hash = crypto:hash(Algo,[<<"blob ">>,integer_to_binary(byte_size(Data)),0,Data]),
    binary:encode_hex(Hash,lowercase).

%% Build a complete Git tree in a disposable index. Only bytes already
%% checked by ERM enter Git. Ignore rules, text filters and the agent's own
%% progress notifications cannot decide which files become a candidate.
build(#{repo:=Repo,dir:=Dir,base:=Base,scope:=Scope}=Ctx,Files,Tmp) ->
    Index = [{"GIT_INDEX_FILE",filename:join(Tmp,<<"index">>)}],
    _ = checked(Repo,["read-tree",Base],Index),
    Seen = inspect(Ctx),
    Removed = maps:keys(maps:without(maps:keys(Seen),Files)),
    lists:foreach(fun(N) ->
        erm_work_os:checkpoint(),
        checked(Repo,["update-index","--force-remove","--",N],Index)
    end,Removed),
    Blob = filename:join(Tmp,<<"blob">>),
    maps:foreach(fun(N,Meta) ->
        erm_work_os:checkpoint(),
        {Mode,Data} = read(filename:join(Dir,N),Meta),
        Oid = blob_id(Data,Base),
        case maps:get(N,Files,missing) of
            {Mode,Oid} -> ok;
            _ ->
                require(byte_size(Data) =< ?MAX_PATCH andalso binary:match(Data,<<0>>) =:= nomatch,
                        "Expected a plain text Codex change up to 16 MiB"),
                no_private_key(Data),
                ok = file:write_file(Blob,Data),
                Oid = git(Repo,["hash-object","-w","--no-filters","--",Blob]),
                checked(Repo,["update-index","--add","--cacheinfo",Mode,Oid,N],Index)
        end
    end,Seen),
    require(Seen =:= inspect(Ctx),"Workspace changed during capture"),
    Tree = string:trim(checked(Repo,["write-tree"],Index)),
    case git(Repo,["rev-parse",<<Base/binary,"^{tree}">>]) of
        Tree -> none;
        _ ->
            _ = erm_work_git:validate_delta(Repo,Base,Tree,Scope),
            Patch = erm_work_git:raw(Repo,["diff-tree","-r","-p","--full-index","--no-commit-id",
                "--no-renames","--no-color","--no-ext-diff","--no-textconv","--binary",
                "--src-prefix=a/","--dst-prefix=b/",Base,Tree,"--"]),
            {Tree,Patch}
    end.
