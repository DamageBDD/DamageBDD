%% Git plumbing for ERM Workbench. Never apply an inbox patch to a checkout.
-module(erm_work_git).

-export([git/2, raw/2, run/2, oid/2, common/1, worktrees/1, clean/4, with_blobs/2,
         checked/3, private_dir/2, safe_path/2, scope_paths/1, merge_status/2,
         archive/3, validate_delta/4, validate_delta/5, prepare/5, merge_candidate/5, release_tag/2]).

-import(erm_work_os, [require/2, realpath/1]).

-define(GIT, "/usr/bin/git").
-define(FIXED, ["--no-pager", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"]).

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
    require(oid(Repo, Main) =:= Main andalso Main =/= <<>> andalso
            oid(Repo, Candidate) =:= Candidate andalso Candidate =/= <<>>,
            "Cannot merge without both pinned commit IDs"),
    Bases = binary:split(git(Repo, ["merge-base", "--all", Main, Candidate]), <<"\n">>, [global]),
    require(length(Bases) =:= 1, "Cannot merge multiple common ancestors automatically"),
    [Ancestor] = Bases,
    Paths = validate_delta(Repo, Ancestor, Candidate, Scope),
    Tree = private_dir(common(Repo), fun(Dir) ->
        Index = [{"GIT_INDEX_FILE", unicode:characters_to_list(filename:join(Dir, <<"index">>))}],
        checked(Repo, ["read-tree", "-i", "-m", "--aggressive", Ancestor, Main, Candidate], Index),
        Raw = checked(Repo, ["ls-files", "--unmerged", "--full-name", "-z"], Index),
        Groups = lists:foldl(fun stage/2, #{}, binary:split(Raw, <<0>>, [global, trim])),
        require(map_size(Groups) =< 64, "Cannot merge more than 64 overlapping files at once"),
        lists:foreach(fun({Path, Entries}) ->
            erm_work_os:checkpoint(),
            require(lists:member(Path, Paths), "Cannot merge a file/directory collision"),
            {Mode, Hash} = erm_work_semantic:resolve(Repo, Dir, Path, Entries),
            checked(Repo, ["update-index", "--add", "--cacheinfo", Mode, Hash, Path], Index)
        end, lists:sort(maps:to_list(Groups))),
        string:trim(checked(Repo, ["write-tree"], Index))
    end),
    Changed = validate_delta(Repo, Main, Tree, Scope),
    erm_work_os:checkpoint(),
    require(Changed -- Paths =:= [], "Cannot merge changes outside the original proposal"),
    git(Repo, ["commit-tree", Tree, "-p", Main, "-p", Candidate, "-m", Message]).

stage(Row, Acc) ->
    [Metadata, Name] = binary:split(Row, <<"\t">>),
    [Mode, Hash, Stage] = binary:split(Metadata, <<" ">>, [global]),
    Entries = maps:get(Name, Acc, #{}),
    require(not maps:is_key(Stage, Entries), "Cannot merge duplicate Git stages"),
    Acc#{Name => Entries#{Stage => {Mode, Hash}}}.
