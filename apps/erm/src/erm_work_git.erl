%% Git plumbing for ERM Workbench. Never apply an inbox patch to a checkout.
-module(erm_work_git).

-export([git/2, raw/2, run/2, oid/2, common/1, worktrees/1, clean/4, with_blobs/2,
         checked/3, private_dir/2, safe_path/2, scope_paths/1, merge_status/2,
         conflict_plan/5, verification_preview/6, preview_evidence/6, premerge/1, resolve_conflicts/8, resolve_conflicts/9, check_resolution/1, first_marker/1,
         archive/3, validate_delta/4, validate_delta/5, prepare/5, merge_candidate/5, release_tag/2]).

-import(erm_work_os, [require/2, realpath/1]).

-define(GIT, "/usr/bin/git").
-define(FIXED, ["--no-pager", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"]).
-define(MAX_REVIEW_FILE, (4 bsl 20)).
-define(MAX_REVIEW, (32 bsl 20)).

run(Repo, Args) ->
    run(Repo, Args, []).

git_env(Extra) ->
    %% A long-lived desktop may have model tokens, bridge credentials,
    %% agents, cookies and release flags. Git needs none of those.
    Keep = ["HOME","USER","LOGNAME","XDG_CONFIG_HOME","TZ"],
    Clear = [{K, false} || {K,_} <- os:env(), not lists:member(K,Keep)],
    Settings = [{"PATH","/usr/bin:/bin"},{"GIT_TERMINAL_PROMPT", "0"}, {"GIT_NO_REPLACE_OBJECTS", "1"},
                {"GIT_NO_LAZY_FETCH", "1"}, {"LC_ALL", "C"}],
    maps:to_list(maps:from_list(Clear ++ Settings ++ Extra)).

run(Repo, Args, Extra) ->
    %% Diagnostics cannot be concatenated with the bytes of a tracked file.
    Stderr = case Args of
        [Blob | _] when Blob =:= <<"cat-file">>; Blob =:= "cat-file" -> inherit;
        ["merge-file"|_] -> inherit;
        _ -> merge
    end,
    erm_work_os:run(?GIT, ?FIXED ++ Args,
                    #{cwd => Repo, env => git_env(Extra), timeout => 120000,
                      max => 512 bsl 20, stderr => Stderr}).

raw(Repo, Args) ->
    checked(Repo, Args, []).

checked(Repo, [Cmd | _] = Args, Extra) ->
    case run(Repo, Args, Extra) of
        {0, Out} -> Out;
        {Code, Msg} ->
            throw({work_error, iolist_to_binary(["git ", Cmd, " failed (", integer_to_binary(Code),
                                                ") ", diagnostic(Msg)])})
    end.

diagnostic(Msg) ->
    Max = min(1500, byte_size(Msg)),
    case unicode:characters_to_binary(binary:part(Msg, 0, Max)) of
        Bin when is_binary(Bin) -> Bin;
        {_, Prefix, _} -> Prefix
    end.

git(Repo, Args) ->
    string:trim(raw(Repo, Args), trailing, "\n").

oid(Repo, Ref) ->
    case run(Repo, ["rev-parse", "--verify", "--end-of-options", iolist_to_binary([Ref, "^{commit}"])]) of
        {0, Out} -> string:trim(Out);
        _ -> <<>>
    end.

%% Publish a new release tag only while main is still the tested commit.
%% Git verifies and locks main and creates the tag inside one ref transaction.
%% The explicit commit acknowledgement proves publication before closing the
%% port; never interpret a partial success or overwrite an existing tag.
release_tag(Repo, Head) ->
    require(full_oid(Head), "Expected a full release commit ID"),
    Tag = <<"refs/tags/erm-verified-",Head/binary>>,
    Transaction = ["start\noption no-deref\nverify refs/heads/main ",Head,
        "\noption no-deref\ncreate ",Tag," ",Head,"\nprepare\ncommit\n"],
    Port = open_port({spawn_executable,?GIT},
        [binary,exit_status,use_stdio,stderr_to_stdout,hide,{cd,Repo},
         {env,git_env([])},{args,?FIXED ++ ["update-ref","--stdin"]}]),
    try
        true = port_command(Port,Transaction),
        release_ack(Port,<<>>,erlang:monotonic_time(millisecond)+120000)
    after
        try port_close(Port) catch error:badarg -> ok end
    end.

release_ack(Port, Acc, Deadline) ->
    Timeout = max(0,Deadline-erlang:monotonic_time(millisecond)),
    receive
        {Port,{data,Data}} ->
            Out = <<Acc/binary,Data/binary>>,
            require(byte_size(Out) =< 16384,"Release tag transaction output limit"),
            case Out of
                <<"start: ok\nprepare: ok\ncommit: ok\n">> -> ok;
                _ -> release_ack(Port,Out,Deadline)
            end;
        {Port,{exit_status,_}} ->
            require(false,"Release tag transaction failed: main moved or the tag already exists")
    after Timeout ->
        require(false,"Release tag outcome unknown; refresh release status before retrying")
    end.

%% The store pins refs/heads/main, even when opened from a linked worktree.
%% A prepared integration can exist before verification has finished. Only
%% reachability counts. Do not infer a merge from the base, branch or preview.
merge_status(#{repo := Repo, main := Main}, #{<<"state">> := State} = Item) ->
    Candidate = maps:get(<<"candidate">>, Item, null),
    Integration = maps:get(<<"integration">>, Item, null),
    Recorded = lists:member(State, [<<"pending_learning">>, <<"pending_deployment">>,
                                    <<"completed">>, <<"retired">>]),
    Early = lists:member(State, [<<"creating">>, <<"active">>, <<"exported">>,
                                 <<"received">>, <<"repair">>]),
    Base = maps:get(<<"base">>, Item, null),
    Valid = full_oid(Main) andalso same_format(Candidate, Main) andalso
            Candidate =/= Base andalso (same_format(Integration, Main) orelse
                                       (Integration =:= null andalso not Recorded)),
    if
        Early -> unmerged;
        not Recorded, Integration =:= null, Candidate =:= Base orelse Candidate =:= null -> unmerged;
        not Valid -> unknown;
        true ->
            try evidence(Repo, Main, Candidate, Integration, Recorded)
            catch throw:{work_error, _} -> unknown end
    end;
merge_status(_, _) -> unknown.

same_format(Id, Main) -> full_oid(Id) andalso byte_size(Id) =:= byte_size(Main).

evidence(Repo, Main, Candidate, null, false) ->
    case run(Repo, ["merge-base", "--is-ancestor", Candidate, Main]) of
        {0, _} -> {candidate_on_main, Candidate};
        {1, _} -> unmerged;
        _ -> unknown
    end;
evidence(Repo, Main, Candidate, Integration, Recorded) ->
    case run(Repo, ["merge-base", "--is-ancestor", Integration, Main]) of
        {0, _} ->
            %% Normal and semantic integration both use the exact candidate
            %% as the second parent. Reject stale evidence for an older patch.
            case oid(Repo, <<Integration/binary, "^2">>) of
                Candidate -> {merged, Integration};
                _ -> unknown
            end;
        {1, _} when Recorded -> missing;
        {1, _} -> evidence(Repo, Main, Candidate, null, false);
        _ -> unknown
    end.

full_oid(Id) ->
    is_binary(Id) andalso
    re:run(Id, <<"\\A[a-f0-9]{40}(?:[a-f0-9]{24})?\\z">>, [{capture, none}]) =:= match.

common(Repo) ->
    realpath(git(Repo, ["rev-parse", "--path-format=absolute", "--git-common-dir"])).

clean(Repo, Path, Branch, Expected) ->
    require(filelib:is_dir(Path) andalso
            realpath(git(Path, ["rev-parse", "--show-toplevel"])) =:= Path,
            "Managed worktree missing. Run doctor or recover."),
    require(common(Path) =:= common(Repo), "Wrong repository"),
    require(git(Path, ["symbolic-ref", "-q", "HEAD"]) =:= <<"refs/heads/", Branch/binary>>,
            "Wrong branch"),
    require(is_binary(Expected) andalso Expected =/= <<>> andalso oid(Path, <<"HEAD">>) =:= Expected,
            "Branch moved. Refresh or recover first."),
    GitDir = git(Path, ["rev-parse", "--absolute-git-dir"]),
    lists:foreach(fun(Marker) ->
        require(file:read_link_info(filename:join(GitDir, Marker)) =:= {error, enoent},
                [Marker, " in progress. Resolve it in ", Path, " first."])
    end, ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "REBASE_HEAD",
          "rebase-apply", "rebase-merge", "sequencer", "index.lock", "BISECT_LOG"]),
    require(git(Path, ["status", "--porcelain=v1", "--untracked-files=normal",
                       "--ignore-submodules=none"]) =:= <<>>,
            ["Uncommitted work in ", Path, ". Preserve it first."]).

worktrees(Repo) ->
    Data = raw(Repo, ["worktree", "list", "--porcelain", "-z"]),
    maps:from_list([worktree(Record) || Record <- binary:split(Data, <<0,0>>, [global, trim])]).

worktree(Record) ->
    [<<"worktree ", Path/binary>> | Fields] = binary:split(Record, <<0>>, [global]),
    Branch = case [B || <<"branch refs/heads/", B/binary>> <- Fields] of
        [] -> <<>>;
        [B] -> B
    end,
    {Path, Branch}.

%% One request in flight at a time. Verify the exact object ID, type and
%% framing, even when the port splits a header or a binary blob across reads.
with_blobs(Repo, Fun) ->
    Port = open_port({spawn_executable, ?GIT},
                     [binary, exit_status, use_stdio, {cd, Repo}, {env, git_env([])},
                      {args, ?FIXED ++ ["cat-file", "--batch"]}]),
    try
        Fun(fun(Id) ->
            require(full_oid(Id), "Expected a full Git object ID"),
            true = port_command(Port, [Id, $\n]),
            read_header(Port, Id, <<>>, erlang:monotonic_time(millisecond) + 120000)
        end)
    after
        try port_close(Port) catch error:badarg -> ok end
    end.

chunk(Port, Deadline) ->
    erm_work_os:checkpoint(),
    Remaining = Deadline - erlang:monotonic_time(millisecond),
    require(Remaining > 0,"Git object read timed out"),
    receive
        {Port, {data, Bytes}} -> Bytes;
        {Port, {exit_status, _}} -> throw({work_error, <<"Truncated Git object">>})
    after min(Remaining,150) -> chunk(Port, Deadline)
    end.

read_header(Port, Id, Prev, Deadline) ->
    More = chunk(Port, Deadline),
    Len = byte_size(Id),
    case binary:split(<<Prev/binary, More/binary>>, <<"\n">>) of
        [Part] when byte_size(Part) < 96 -> read_header(Port, Id, Part, Deadline);
        [<<Id:Len/binary, " blob ", N/binary>>, Rest] when byte_size(N) =< 10 ->
            Size = binary_to_integer(N),
            require(Size >= 0 andalso Size =< 512 bsl 20, "Git object exceeds size limit"),
            read_blob(Port, Size, Rest, [], Deadline);
        _ -> throw({work_error, <<"Missing or unexpected Git object">>})
    end.

read_blob(Port, Left, Bytes, Acc, Deadline) when byte_size(Bytes) =< Left ->
    read_blob(Port, Left - byte_size(Bytes), chunk(Port, Deadline), [Bytes | Acc], Deadline);
read_blob(_, Left, Bytes, Acc, _) ->
    case Bytes of
        <<Last:Left/binary, $\n>> -> iolist_to_binary(lists:reverse([Last | Acc]));
        _ -> throw({work_error, <<"Invalid Git object boundary">>})
    end.

%% Check the actual paths reported by the Git object database, including
%% both ends of a rename. Never trust the patch's human-readable headers.
scope_paths(Scope) ->
    Parts = binary:split(Scope, <<",">>, [global]),
    require(length(Parts) =< 8 andalso length(lists:usort(Parts)) =:= length(Parts)
        andalso lists:all(fun(P) -> re:run(P, <<"^apps/[a-z][a-z0-9_]{0,127}\\z">>,
            [{capture,none}]) =:= match end, Parts),
        "Use up to eight distinct comma-separated apps/NAME scopes"),
    Parts.

safe_path(Path, Scope) ->
    lists:any(fun(Root) -> safe_path_one(Path,Root) end, scope_paths(Scope)).

safe_path_one(Path, Scope) ->
    Size = byte_size(Scope),
    case Path of
        <<Scope:Size/binary, "/", _/binary>> ->
            is_binary(unicode:characters_to_binary(Path)) andalso
            lists:all(fun safe_part/1, binary:split(Path, <<"/">>, [global])) andalso
            re:run(Path, <<"[\\\\\\p{C}\\p{Zl}\\p{Zp}]|"
                           "(\\.(key|pem|p12|pfx|jks|kdbx|cookie)|"
                           "/(credentials|id_rsa|id_ed25519|secrets?)(\\..*)?)$">>,
                   [caseless, unicode, ucp, {capture, none}]) =:= nomatch;
        _ -> false
    end.

safe_part(Part) ->
    case string:casefold(Part) of
        <<>> -> false;
        <<".">> -> false;
        <<"..">> -> false;
        <<".git", _/binary>> -> false;
        <<".env", _/binary>> -> false;
        _ -> true
    end.

private_dir(Parent, Fun) ->
    Dir = filename:join(Parent, erm_work_os:key()),
    require(file:make_dir(Dir) =:= ok, "Cannot create private Git staging directory"),
    try
        ok = file:change_mode(Dir, 8#700),
        Fun(Dir)
    after
        file:del_dir_r(Dir)
    end.

%% Write committed blobs only. A private, same-filesystem staging directory
%% allows publication without overwriting any existing export or symlink.
archive(Repo, Dest, #{<<"base">> := Base, <<"scope">> := Scope} = Manifest) ->
    Listing = raw(Repo, ["ls-tree", "-rz", "--full-tree", Base, "--"] ++ scope_paths(Scope)),
    require(Listing =/= <<>>, "No tracked source in that scope"),
    private_dir(filename:dirname(Dest), fun(Tmp) ->
        File = filename:join(Tmp, <<"export.tar.gz">>),
        {ok, Tar} = erl_tar:open(File, [write, compressed]),
        Result = try
            Rows = binary:split(Listing, <<0>>, [global, trim]),
            {Files, Skipped} = with_blobs(Repo, fun(Read) ->
                lists:foldl(fun(Row, Acc) ->
                    erm_work_os:checkpoint(),
                    export_blob(Read, Scope, Tar, Tmp, Row, Acc)
                end, {#{}, []}, Rows)
            end),
            require(map_size(Files) > 0, "Scope contains no exportable files"),
            Full = Manifest#{<<"files">> => Files, <<"excluded">> => lists:reverse(Skipped)},
            add(Tar, <<"ERM-WORKITEM.json">>, iolist_to_binary(json:encode(Full))),
            add(Tar, <<"REQUEST.md">>, request(Manifest)),
            {Full, map_size(Files), length(Skipped)}
        after
            ok = erl_tar:close(Tar)
        end,
        erm_work_os:checkpoint(),
        ok = file:change_mode(File, 8#600),
        require(file:make_link(File, Dest) =:= ok, ["Cannot publish export ", Dest]),
        Result
    end).

request(#{<<"base">> := Base, <<"token">> := Token, <<"intent">> := Intent}) ->
    iolist_to_binary([
        "Return one downloadable attachment named erm-", Token, ".patch as a plain "
        "Git diff relative to this exact snapshot. No Markdown or commentary in the file. "
        "Include the following two header lines once before the first diff --git line, verbatim. "
        "Do not patch the manifest or request. Stay within the exported scope.\n\n",
        "X-ERM-Export: ", Token, "\nX-ERM-Base: ", Base, "\n\n", Intent, "\n"]).

export_blob(Read, Scope, Tar, Tmp, Row, {Files, Skipped}) ->
    [Meta, Name] = binary:split(Row, <<"\t">>),
    [Mode, Kind, Id] = binary:split(Meta, <<" ">>, [global]),
    Allowed = Kind =:= <<"blob">> andalso lists:member(Mode, [<<"100644">>, <<"100755">>])
        andalso safe_path(Name, Scope),
    case Allowed andalso Read(Id) of
        false -> {Files, [Name | Skipped]};
        Bin ->
            case re:run(Bin, <<"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----">>, [{capture, none}]) of
                match -> {Files, [Name | Skipped]};
                nomatch ->
                    %% erl_tar uses 0644 for binary inputs. For an executable,
                    %% supply a file with its original mode instead.
                    case Mode of
                        <<"100755">> ->
                            Scratch = filename:join(Tmp, <<"executable">>),
                            ok = file:write_file(Scratch, Bin),
                            ok = file:change_mode(Scratch, 8#755),
                            add(Tar, Name, unicode:characters_to_list(Scratch));
                        _ -> add(Tar, Name, Bin)
                    end,
                    {Files#{Name => Id}, Skipped}
            end
    end.

add(Tar, Name, Data) ->
    ok = erl_tar:add(Tar, Data, unicode:characters_to_list(Name), []).

validate_delta(Repo, Base, Tree, Scope) ->
    validate_delta(Repo, Base, Tree, Scope, all).

validate_delta(Repo, Base, Tree, Scope, Allowed) ->
    Raw = raw(Repo, ["diff-tree", "-r", "--no-commit-id", "--no-renames", "--raw",
                     "-z", Base, Tree, "--"]),
    require(Raw =/= <<>>, "Empty change"),
    paths(binary:split(Raw, <<0>>, [global, trim]), Scope, Allowed).

paths([], _, _) -> [];
paths([<<":", Meta/binary>>, Name | Rest], Scope, Allowed) ->
    [Old, New | _] = binary:split(Meta, <<" ">>, [global]),
    require(safe_path(Name, Scope), ["Outside permitted scope or sensitive path ", Name]),
    Modes = [<<"000000">>, <<"100644">>, <<"100755">>],
    require(lists:member(Old, Modes) andalso lists:member(New, Modes)
            andalso (New =/= <<"100755">> orelse Old =:= New),
            "Symlink, submodule or executable change"),
    require(Allowed =:= all orelse Old =:= <<"000000">> orelse maps:is_key(Name, Allowed),
            ["Patch edits a file excluded from export ", Name]),
    [Name | paths(Rest, Scope, Allowed)];
paths(_, _, _) -> throw({work_error, <<"Unexpected Git delta">>}).

prepare(Repo, Home, #{<<"base">> := Base, <<"scope">> := Scope, <<"files">> := Files},
        Patch, Message) ->
    %% Git emits an unprefixed marker line. A source hunk can itself discuss
    %% that marker, including when the patch updates this validator.
    require(binary:match(Patch, <<0>>) =:= nomatch andalso
            re:run(Patch, <<"^GIT binary patch\\r?$">>, [multiline, {capture, none}]) =:= nomatch andalso
            re:run(Patch, <<"^diff --git ">>, [multiline, {capture, none}]) =:= match,
            "Expected a plain text Git patch"),
    Tree = private_dir(Home, fun(Dir) ->
        Index = [{"GIT_INDEX_FILE", unicode:characters_to_list(filename:join(Dir, <<"index">>))}],
        Input = filename:join(Dir, <<"input.patch">>),
        ok = file:write_file(Input, Patch, [exclusive]),
        checked(Repo, ["read-tree", Base], Index),
        erm_work_os:checkpoint(),
        checked(Repo, ["apply", "--cached", "--whitespace=error", "--", Input], Index),
        string:trim(checked(Repo, ["write-tree"], Index))
    end),
    Paths = validate_delta(Repo, Base, Tree, Scope, Files),
    erm_work_os:checkpoint(),
    {git(Repo, ["commit-tree", Tree, "-p", Base, "-m", Message]), Paths}.

%% Both preview and explicit integration use this exact reconciliation path.
%% read-tree resolves only whole-object choices. Never run Git's text merge
%% drivers first, since they can silently combine incompatible function edits.
merge_candidate(Repo, Main, Candidate, Scope, Message) ->
    merge_index(Repo, Main, Candidate, Scope, automatic, fun(Dir, Index, Groups, Paths) ->
        lists:foreach(fun({Path, Entries}) ->
            erm_work_os:checkpoint(),
            {Mode, Hash} = erm_work_semantic:resolve(Repo, Dir, Path, Entries),
            stage_blob(Repo, Index, Path, Mode, Hash)
        end, Groups),
        merge_commit(Repo, Main, Candidate, Scope, Message, Index, Paths)
    end).

%% Workbench plans and applies in separate private indexes. Only the latter
%% creates a preview commit. Neither operation updates any ref or checkout.
conflict_plan(Repo, Base, Main, Candidate, Scope) ->
    review_index(Repo, Base, Main, Candidate, Scope,
        fun(Pin, Rows, _, _, _) -> {Pin, Rows} end).

%% EUnit can test a complete, clean proposal. Integration still uses
%% merge_candidate/5 or the exact verified preview pinned by a receipt.
verification_preview(Repo, Base, Main, Candidate, Scope, Message) ->
    {Commit, Pin, Edits, _} = preview_evidence(Repo, Base, Main, Candidate, Scope, Message),
    {Commit, Pin, Edits}.

premerge(Rows) ->
    maps:from_list([{P,E} || #{<<"path">>:=P,<<"clean">>:=true,<<"evidence">>:=E} <- Rows]).

preview_evidence(Repo, Base, Main, Candidate, Scope, Message) ->
    review_index(Repo, Base, Main, Candidate, Scope, fun(Pin, Rows, Dir, Index, Paths) ->
        Edits = maps:from_list([clean_proposal(Row) || Row <- Rows]),
        Commit = commit_review(Repo, Main, Candidate, Scope, Message, Rows, Edits, Dir, Index, Paths),
        {Commit, Pin, Edits, premerge(Rows)}
    end).

clean_proposal(#{<<"clean">> := true, <<"path">> := Path, <<"proposed">> := Text}) ->
    {Path, Text};
clean_proposal(#{<<"kind">> := <<"modify_delete">>, <<"path">> := Path}) ->
    throw({work_error, <<"Cannot merge addition, deletion, rename or mode conflict on ",Path/binary>>});
clean_proposal(#{<<"reason">> := Why}) -> throw({work_error, Why}).

resolve_conflicts(Repo, Base, Main, Candidate, Scope, Pin, Edits, Message) ->
    {Commit,ok} = resolve_conflicts(Repo, Base, Main, Candidate, Scope, Pin, Edits, Message, fun(_) -> ok end),
    Commit.

resolve_conflicts(Repo, Base, Main, Candidate, Scope, Pin, Edits, Message, Validate) ->
    review_index(Repo, Base, Main, Candidate, Scope, fun(Current, Rows, Dir, Index, Paths) ->
        require(Current =:= Pin, "Merge inputs changed. Reopen conflict review."),
        Result = Validate(Rows),
        Commit = commit_review(Repo, Main, Candidate, Scope, Message, Rows, Edits, Dir, Index, Paths),
        {Commit,Result}
    end).

commit_review(Repo, Main, Candidate, Scope, Message, Rows, Edits, Dir, Index, Paths) ->
    Expected = [P || #{<<"path">> := P} <- Rows],
    require(is_map(Edits) andalso lists:sort(maps:keys(Edits)) =:= Expected,
            "Review every conflict and only edit files from this plan."),
    lists:foldl(fun(Path, Total) ->
        Data = maps:get(Path, Edits),
        check_resolution(Data),
        review_size(Total + byte_size(Data))
    end, 0, Expected),
    lists:foreach(fun(#{<<"path">> := Path, <<"mode">> := Mode} = Row) ->
        erm_work_os:checkpoint(),
        Data = maps:get(Path, Edits),
        Hash = case Row of
            #{<<"kind">> := <<"modify_delete">>, <<"main">> := MainText, <<"main_blob">> := Blob} ->
                %% Both the blob and mode come from the rebuilt index.
                require(Data =:= MainText, ["Expected the exact main version of ",Path]),
                Blob;
            _ -> review_hash(Repo, Dir, Data)
        end,
        stage_blob(Repo, Index, Path, Mode, Hash)
    end, Rows),
    Commit = merge_commit(Repo, Main, Candidate, Scope, Message, Index, Paths),
    require(oid(Repo, <<"refs/heads/main">>) =:= Main,
            "Main advanced. Reopen conflict review."),
    Commit.

merge_index(Repo, Main, Candidate, Scope, Expected, Fun) ->
    require(oid(Repo, Main) =:= Main andalso Main =/= <<>> andalso
            oid(Repo, Candidate) =:= Candidate andalso Candidate =/= <<>>,
            "Cannot merge without both pinned commit IDs"),
    Bases = binary:split(git(Repo, ["merge-base", "--all", Main, Candidate]), <<"\n">>, [global]),
    require(length(Bases) =:= 1, "Cannot merge multiple common ancestors automatically"),
    [Ancestor] = Bases,
    require(Expected =:= automatic orelse Expected =:= Ancestor,
            "The work item base is no longer the merge base."),
    Paths = validate_delta(Repo, Ancestor, Candidate, Scope),
    private_dir(common(Repo), fun(Dir) ->
        Index = [{"GIT_INDEX_FILE", unicode:characters_to_list(filename:join(Dir, <<"index">>))}],
        checked(Repo, ["read-tree", "-i", "-m", "--aggressive", Ancestor, Main, Candidate], Index),
        Raw = checked(Repo, ["ls-files", "--unmerged", "--full-name", "-z"], Index),
        Groups = lists:foldl(fun stage/2, #{}, binary:split(Raw, <<0>>, [global, trim])),
        require(map_size(Groups) =< 64, "Cannot merge more than 64 overlapping files at once"),
        require(maps:keys(Groups) -- Paths =:= [], "Cannot merge a file/directory collision"),
        Fun(Dir, Index, lists:sort(maps:to_list(Groups)), Paths)
    end).

review_hash(Repo, Dir, Data) ->
    File = filename:join(Dir, erm_work_os:key()),
    ok = file:write_file(File, Data, [exclusive]),
    git(Repo, ["hash-object","-w","--no-filters","--",File]).

stage_blob(Repo, Index, Path, Mode, Hash) ->
    checked(Repo, ["update-index", "--add", "--cacheinfo", Mode, Hash, Path], Index).

merge_commit(Repo, Main, Candidate, Scope, Message, Index, Paths) ->
    Tree = string:trim(checked(Repo, ["write-tree"], Index)),
    Changed = validate_delta(Repo, Main, Tree, Scope),
    erm_work_os:checkpoint(),
    require(Changed -- Paths =:= [], "Cannot merge changes outside the original proposal"),
    git(Repo, ["commit-tree", Tree, "-p", Main, "-p", Candidate, "-m", Message]).

%% The immutable candidate and user checkout remain intact. A retired
%% runner and its helper may both be absent on main. Remove those paths
%% from this temporary index only when the full replacement was proven.
retain_main(Repo,Index,Kept) ->
    maps:foreach(fun(Path,Entry) ->
        erm_work_os:checkpoint(),
        case Entry of
            absent -> checked(Repo,["update-index","--force-remove","--",Path],Index);
            {Mode,Blob} -> stage_blob(Repo,Index,Path,Mode,Blob)
        end
    end,Kept).

retention_evidence([],_) -> [];
retention_evidence(Rows,Kept) when map_size(Kept) =:= 0 -> Rows;
retention_evidence([#{<<"evidence">>:=Evidence}=Row|Rest],Kept) ->
    [Row#{<<"evidence">>:=Evidence#{<<"retained_main">>=>lists:sort(maps:keys(Kept))}}|Rest];
retention_evidence([Row|Rest],Kept) -> [Row|retention_evidence(Rest,Kept)].

%% A successful automatic resolution remains authoritative. Bind every Git
%% stage and automatic result to this review, even when the editor only shows
%% one file. Never trust paths, modes or object IDs returned by the UI.
review_index(Repo, Base, Main, Candidate, Scope, Fun) ->
    require(full_oid(Main) andalso same_format(Base, Main) andalso same_format(Candidate, Main)
            andalso oid(Repo, <<"refs/heads/main">>) =:= Main
            andalso git(Repo, ["rev-list","--parents","-1",Candidate]) =:= <<Candidate/binary," ",Base/binary>>,
            "Expected current main and the original single-parent candidate."),
    merge_index(Repo, Main, Candidate, Scope, Base, fun(Dir, Index, AllGroups, Paths) ->
        {Kept,Bundle} = erm_work_merge_memory:prepare(Repo,Base,Main,Candidate,Paths,AllGroups),
        retain_main(Repo,Index,Kept),
        Groups = [{P,E} || {P,E} <- AllGroups, not is_map_key(P,Kept)],
        {Drafts, Decisions, SizeUsed} = lists:foldl(fun({Path, Entries}, {Acc, Proof, Total}) ->
            erm_work_os:checkpoint(),
            require(not lists:member(<<".codex">>, filename:split(string:casefold(Path))),
                    "Cannot review hidden Codex configuration."),
            case review_entry(Repo, Dir, Path, Entries) of
                {automatic, Mode, Hash} ->
                    stage_blob(Repo, Index, Path, Mode, Hash),
                    {Acc, [{Path,Mode,Hash}|Proof], Total};
                {manual, Entry, Size} ->
                    Digest = erm_work_os:digest(maps:get(<<"proposed">>, Entry)),
                    {[Entry|Acc], [{Path,manual,Digest}|Proof], review_size(Total + Size)}
            end
        end, {[],[],0}, Groups),
        check_deletions(Repo, Base, Candidate, Drafts, Paths),
        Answers = erm_work_merge_memory:recall(Repo, Main, Drafts, Groups, Bundle),
        {Rows, Proof} = apply_memory(Repo,Dir,Index,Drafts,SizeUsed,Decisions,Answers),
        require(oid(Repo, <<"refs/heads/main">>) =:= Main,
                "Main advanced. Reopen conflict review."),
        DecisionsUsed = case map_size(Kept) of 0 -> Proof; _ -> {Kept,Proof} end,
        Stamp = {common(Repo), Base, Main, Candidate, Scope, AllGroups, DecisionsUsed},
        Pin = erm_work_os:digest(term_to_binary(Stamp, [deterministic])),
        Fun(Pin, retention_evidence(lists:reverse(Rows),Kept), Dir, Index, Paths)
    end).

%% A missing or newly disallowed answer must leave normal review usable.
%% Pin both the integrated source and result hash only when they were used.
apply_memory(_,_,_,Drafts,_,Decisions,Answers) when map_size(Answers) =:= 0 ->
    {Drafts,Decisions};
apply_memory(Repo,Dir,Index,Drafts,SizeUsed,Decisions,Answers) ->
    try
        %% A runner depends on its sources. Resolve exact learned answers
        %% first, then validate runner proposals against the combined index.
        Runners = maps:filter(fun
            (_, {runner,_,_,_}) -> true;
            (_, _) -> false
        end, Answers),
        Other = maps:without(maps:keys(Runners),Answers),
        {Ready,Used} = apply_proposals(Repo,Index,Drafts,SizeUsed,Other),
        stage_runner_sources(Repo,Dir,Index,Ready,Runners),
        {Rows,_} = apply_proposals(Repo,Index,Ready,Used,Runners),
        {Rows,{Decisions,erm_work_os:digest(term_to_binary(Answers,[deterministic]))}}
    catch
        throw:{work_error,_} -> {Drafts,Decisions}
    end.

apply_proposals(_,_,Rows,Used,Answers) when map_size(Answers) =:= 0 -> {Rows,Used};
apply_proposals(Repo,Index,Rows,SizeUsed,Answers) ->
    lists:mapfoldl(fun(#{<<"path">>:=Path,<<"proposed">>:=Draft}=Row,Used) ->
        case maps:find(Path,Answers) of
            error -> {Row,Used};
            {ok,Pick} ->
                case proposal(Repo,Index,Path,Pick) of
                    hold -> {Row,Used};
                    {Text,Provenance} ->
                        check_resolution(Text),
                        {maps:merge(Row#{<<"clean">>=>true,<<"proposed">>:=Text},Provenance),
                         review_size(Used - byte_size(Draft) + byte_size(Text))}
                end
        end
    end,SizeUsed,Rows).

%% Clean three-way drafts are normally written during commit_review. Until
%% then their three Git stages hide the source from ls-files --stage. Only
%% materialize validated dependencies in this disposable index. Keep every
%% draft in the plan so commit_review still validates the complete edit set.
stage_runner_sources(_,_,_,_,Runners) when map_size(Runners) =:= 0 -> ok;
stage_runner_sources(Repo,Dir,Index,Rows,Runners) ->
    Needed = maps:from_keys([P || {runner,_,Rule,_} <- maps:values(Runners),
                                 P <- runner_paths(Rule)],true),
    lists:foreach(fun
        (#{<<"path">>:=P,<<"mode">>:=Mode,<<"clean">>:=true,<<"proposed">>:=Text})
                when is_map_key(P,Needed), (Mode =:= <<"100644">> orelse Mode =:= <<"100755">>) ->
            erm_work_os:checkpoint(),
            check_resolution(Text),
            stage_blob(Repo,Index,P,Mode,review_hash(Repo,Dir,Text));
        (_) -> ok
    end,Rows).

runner_paths(#{<<"modules">>:=Names}) ->
    [<<"apps/erm/src/",N/binary,".erl">> || N <- Names].

%% Require the whole build list to be available in the same private
%% index as the preview. A symlink, deletion or unresolved source is a veto.
proposal(Repo,Index,Path,{runner,Text,Rule,Known}) ->
    Paths = runner_paths(Rule),
    Specs = [<<":(literal)",P/binary>> || P <- Paths],
    Raw = checked(Repo,["ls-files","--stage","--full-name","-z","--"|Specs],Index),
    Stages = lists:foldl(fun stage/2,#{},binary:split(Raw,<<0>>,[global,trim])),
    Files = [P || {P,#{<<"0">>:={Mode,_}}} <- maps:to_list(Stages),
                  Mode =:= <<"100644">> orelse Mode =:= <<"100755">>],
    Proof = (maps:remove(<<"modules">>,Rule))#{<<"sources">>=>erm_work_os:digest(Raw),
                                              <<"result">>=>erm_work_os:digest(Text)},
    case {lists:sort(Files) =:= lists:sort(Paths),Known} of
        {false,_} -> hold;
        {true,none} -> {Text,#{<<"evidence">>=>Proof}};
        {true,{Head,Hash}} ->
            case review_blob(Repo,Path,Hash) of
                Text -> {Text,#{<<"evidence">>=>Proof,<<"learned_from">>=>Head}};
                _ -> hold
            end
    end;
proposal(Repo,Index,Path,{confirm,Text,Learned}) ->
    %% Never choose between contradictory pinned and local evidence.
    case proposal(Repo,Index,Path,Learned) of
        {Text,_}=Answer -> Answer;
        _ -> hold
    end;
proposal(_,_,_,{pinned,Text,Proof}) ->
    {Text,#{<<"evidence">>=>Proof}};
proposal(Repo,_,Path,{Head,Hash}) ->
    {review_blob(Repo,Path,Hash),#{<<"learned_from">>=>Head,
        <<"evidence">>=>#{<<"rule">>=><<"exact_inputs_v1">>,<<"source">>=>Head,<<"result">>=>Hash}}}.

%% A stage 1 + 2 pair is only a proposal to keep main. Never infer approval
%% from missing stage 3, or allow a free-form edit of a deleted file.
review_entry(Repo, _, Path, #{<<"1">> := {Mode,B}, <<"2">> := {Mode,M}} = Entries)
        when map_size(Entries) =:= 2, B =/= M,
             (Mode =:= <<"100644">> orelse Mode =:= <<"100755">>) ->
    Base = review_blob(Repo,Path,B),
    Main = review_blob(Repo,Path,M),
    check_resolution(Main),
    {manual, #{<<"kind">> => <<"modify_delete">>, <<"path">> => Path, <<"mode">> => Mode,
       <<"reason">> => <<"Main modified this file and the candidate deleted it.">>,
       <<"main_blob">> => M, <<"base">> => Base, <<"main">> => Main,
       <<"candidate">> => <<>>, <<"proposed">> => Main},
     byte_size(Base) + 2 * byte_size(Main)};
review_entry(Repo, Dir, Path, Entries) ->
    try erm_work_semantic:resolve(Repo, Dir, Path, Entries) of
        {Mode, Hash} -> {automatic, Mode, Hash}
    catch
        throw:{work_error, Why} = Err ->
            case reviewable(Path, Why) of false -> throw(Err); true -> ok end,
            {Entry, Size} = suggestion(Repo, Dir, Path, Entries, Why),
            {manual, Entry, Size}
    end.

%% read-tree also reports a rename source as a deletion. Check the whole
%% candidate delta once, without a pathspec that could hide its destination.
check_deletions(Repo, Base, Candidate, Rows, Paths) ->
    case [P || #{<<"kind">> := <<"modify_delete">>, <<"path">> := P} <- Rows] of
        [] -> ok;
        Keeps ->
            require(Paths -- Keeps =/= [], "Keeping main would leave no candidate changes."),
            %% Do not silently skip rename detection due to diff.renameLimit.
            %% The same bounded Git runner applies as for other merge operations.
            Raw = raw(Repo, ["diff-tree","-r","--no-commit-id","--no-ext-diff","--no-textconv",
                             "--find-renames=50%","-l0","--diff-filter=D","--name-only","-z",
                             Base,Candidate,"--"]),
            Deleted = binary:split(Raw, <<0>>, [global,trim]),
            lists:foreach(fun(P) ->
                require(lists:member(P,Deleted), ["Cannot keep a renamed file at ",P]),
                require(not lists:any(fun(Q) ->
                    binary:match(Q, <<P/binary,"/">>) =:= {0,byte_size(P)+1} orelse
                    binary:match(P, <<Q/binary,"/">>) =:= {0,byte_size(Q)+1}
                end, Paths), ["Cannot keep a file/directory collision at ",P])
            end, Keeps)
    end.

review_blob(Repo, Path, Oid) ->
    Size = binary_to_integer(git(Repo, ["cat-file","-s",Oid])),
    require(Size =< ?MAX_REVIEW_FILE, ["Conflict file exceeds 4 MiB: ",Path]),
    Data = raw(Repo, ["cat-file","blob",Oid]),
    require(byte_size(Data) =:= Size, "Git blob size changed"),
    review_text(Data),
    Data.

%% Never turn an unavailable merger, parser crash, size limit or Git error
%% into permission to edit a path manually.
reviewable(Path, Why) ->
    Prefix = <<"Cannot merge ",Path/binary,". ECAI review required. ">>,
    Why =:= <<"Cannot merge overlapping text changes to ",Path/binary>> orelse
    Why =:= <<"Cannot merge concurrent non-Erlang changes to ",Path/binary>> orelse
    binary:match(Why, Prefix) =:= {0, byte_size(Prefix)}.

suggestion(Repo, Dir, Path,
           #{<<"1">> := {Mode,B}, <<"2">> := {Mode,M}, <<"3">> := {Mode,C}} = Entries, Why)
        when map_size(Entries) =:= 3, (Mode =:= <<"100644">> orelse Mode =:= <<"100755">>) ->
    private_dir(Dir, fun(Tmp) ->
        [Base,Main,Candidate] = [begin
            Data = review_blob(Repo,Path,Oid),
            ok = file:write_file(filename:join(Tmp, Name), Data, [exclusive]),
            Data
        end || {Name,Oid} <- [{"base",B},{"main",M},{"candidate",C}]],
        %% Only a successful three-way merge of the original blobs can
        %% supply an automatic draft. Never infer this from editor text.
        {Code, Proposed} = run(Tmp, ["merge-file","--diff3","-p","--","main","base","candidate"]),
        require(Code =:= 0 orelse (Code > 0 andalso Code =< 127 andalso
                binary:match(Proposed, <<"<<<<<<< main">>) =/= nomatch),
                ["Cannot prepare three-way text for ",Path]),
        review_text(Proposed),
        Clean = Code =:= 0 andalso Proposed =/= <<>> andalso
            (Why =:= <<"Cannot merge concurrent non-Erlang changes to ",Path/binary>> orelse
             Why =:= <<"Cannot merge ",Path/binary,". ECAI review required. attribute_context_changed">> orelse
             %% A layout refusal can mask a same-function conflict.
             %% Accept only a clean replay that contributes no new bytes.
             (Why =:= <<"Cannot merge ",Path/binary,". ECAI review required. attribute_layout_changed">>
              andalso Proposed =:= Main)) andalso
            lists:all(fun(T) -> first_marker(T) =:= nomatch end, [Base,Main,Candidate,Proposed]),
        {#{<<"clean">>=>Clean, <<"path">>=>Path, <<"reason">>=>Why, <<"mode">>=>Mode,
           <<"base">>=>Base, <<"main">>=>Main, <<"candidate">>=>Candidate, <<"proposed">>=>Proposed},
         byte_size(Base) + byte_size(Main) + byte_size(Candidate) + byte_size(Proposed)}
    end);
suggestion(_, _, Path, _, _) ->
    require(false, ["Expected three regular files with matching modes for ",Path]).

review_size(N) ->
    require(N =< ?MAX_REVIEW, "Conflict review exceeds 32 MiB."),
    N.

review_text(Text) ->
    require(is_binary(Text) andalso byte_size(Text) =< ?MAX_REVIEW_FILE andalso
            is_binary(unicode:characters_to_binary(Text)) andalso
            re:run(Text, <<"[\\x00-\\x08\\x0b\\x0c\\x0e-\\x1f\\x7f]|-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----">>,
                   [caseless,{capture,none}]) =:= nomatch,
            "Conflict review requires UTF-8 text up to 4 MiB without binary data or private keys.").

check_resolution(Text) ->
    review_text(Text),
    require(Text =/= <<>>, "An empty resolution cannot be verified."),
    require(first_marker(Text) =:= nomatch,
            "Remove conflict markers before marking the file reviewed.").

%% Byte offsets, including any indentation, for the editor's Find marker.
first_marker(Text) ->
    re:run(Text, <<"^[ \\t]*(?:<{7,}|>{7,}|={7,}|\\|{7,})(?:[ \\t]|\\r?$)">>,
           [multiline,{capture,first,index}]).

stage(Row, Acc) ->
    [Metadata, Name] = binary:split(Row, <<"\t">>),
    [Mode, Hash, Stage] = binary:split(Metadata, <<" ">>, [global]),
    Entries = maps:get(Name, Acc, #{}),
    require(not maps:is_key(Stage, Entries), "Cannot merge duplicate Git stages"),
    Acc#{Name => Entries#{Stage => {Mode, Hash}}}.
