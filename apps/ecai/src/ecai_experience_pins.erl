%% Main-only experience admission. Reuse depends on named immutable Git blobs,
%% not the entire commit. The caller supplies additional dependency paths.
-module(ecai_experience_pins).
-export([current/1, check/5]).
-ifdef(TEST).
-export([check_with/6]).
-endif.

-spec current(binary()) -> {ok, binary()} | {error, atom()}.
current(Commit) ->
    protect(fun() ->
        {ok, admitted(Commit, fun ecai_code_runtime_config:learning_admission/0)}
    end).

-spec check(ecai | erm | damage, atom(), binary(), binary(), [binary()]) ->
    {ok, binary(), [[binary()]]} | {error, atom()}.
check(App, Module, Commit, SourceSha, Paths) ->
    check_with(App, Module, Commit, SourceSha, Paths,
               fun ecai_code_runtime_config:learning_admission/0).

check_with(App, Module, Commit, SourceSha, Paths, Admission) ->
    protect(fun() ->
        Source = source_path(App, Module),
        require(hex(SourceSha, 64), invalid_source_sha),
        require(is_list(Paths) andalso length(Paths) =< 48, invalid_dependencies),
        lists:foreach(fun validate_path/1, Paths),
        Wanted = lists:usort([Source | Paths]),
        Root = admitted(Commit, Admission),
        Tree = git(Root, ["ls-tree", "--full-tree", "-z", "-l", Commit, "--" | Wanted]),
        Rows = [parse_entry(B) || B <- binary:split(Tree, <<0>>, [global]), B =/= <<>>],
        require(lists:sort([P || {P, _, _, _} <- Rows]) =:= Wanted, missing_dependency),
        Pins = [pin(Root, Row, Source, SourceSha) || Row <- Rows],
        %% A checkout may have advanced while we were reading its objects.
        require(admitted(Commit, Admission) =:= Root, repository_changed),
        {ok, Root, lists:sort(Pins)}
    end).

protect(F) ->
    try F()
    catch
        throw:{reject, Why} -> {error, Why};
        _:_ -> {error, admission_failed}
    end.

require(true, _) -> ok;
require(false, Why) -> throw({reject, Why}).

admitted(Commit, Admission) ->
    require(hex(Commit, 40) orelse hex(Commit, 64), invalid_commit),
    case Admission() of
        {ok, #{branch := <<"main">>, head := Commit, working_root := Root}}
          when is_binary(Root), byte_size(Root) > 0 ->
            %% Independent of the admin's branch list and clean-worktree flag.
            require(git(Root, ["rev-parse", "--show-toplevel"]) =:= <<Root/binary, "\n">>,
                    invalid_repository_root),
            require(git(Root, ["symbolic-ref", "-q", "HEAD"]) =:= <<"refs/heads/main\n">>,
                    main_required),
            require(git(Root, ["status", "--porcelain=v1", "-z", "--untracked-files=all",
                               "--ignore-submodules=none"]) =:= <<>>, dirty_worktree),
            require(git(Root, ["rev-parse", "--verify", "HEAD^{commit}"]) =:=
                    <<Commit/binary, "\n">>, stale_commit),
            Root;
        {ok, #{branch := <<"main">>}} -> throw({reject, stale_commit});
        {ok, _} -> throw({reject, main_required});
        {error, dirty_worktree} -> throw({reject, dirty_worktree});
        {error, code_learning_disabled} -> throw({reject, code_learning_disabled});
        {error, detached_head_not_allowed} -> throw({reject, main_required});
        {error, {code_learning_branch_not_allowed, _, _}} -> throw({reject, main_required});
        _ -> throw({reject, admission_failed})
    end.

source_path(App, Module) ->
    require(lists:member(App, [ecai, erm, damage]), invalid_app),
    require(is_atom(Module) andalso Module =/= undefined, invalid_module),
    Name = atom_to_binary(Module),
    require(re:run(Name, <<"^[a-z][a-zA-Z0-9_@]*\\z">>, [{capture, none}]) =:= match,
            invalid_module),
    <<"apps/", (atom_to_binary(App))/binary, "/src/", Name/binary, ".erl">>.

validate_path(P) ->
    require(is_binary(P) andalso byte_size(P) > 0 andalso byte_size(P) =< 1000,
            invalid_dependency_path),
    require(re:run(P, <<"^[A-Za-z0-9_@.+ /-]+\\z">>, [{capture, none}]) =:= match,
            invalid_dependency_path),
    lists:foreach(fun(Part) ->
        require(not lists:member(string:lowercase(Part), [<<>>, <<".">>, <<"..">>, <<".git">>]),
                invalid_dependency_path)
    end, binary:split(P, <<"/">>, [global])).

hex(B, N) ->
    is_binary(B) andalso byte_size(B) =:= N andalso
    re:run(B, <<"^[a-f0-9]+\\z">>, [{capture, none}]) =:= match.

parse_entry(B) ->
    [Header, Path] = binary:split(B, <<"\t">>),
    case binary:split(Header, <<" ">>, [global, trim_all]) of
        [Mode, <<"blob">>, Oid, Size] when Mode =:= <<"100644">>; Mode =:= <<"100755">> ->
            require(hex(Oid, 40) orelse hex(Oid, 64), invalid_blob),
            N = binary_to_integer(Size),
            require(N >= 0 andalso N =< 16#1000000, dependency_too_large),
            {Path, Mode, Oid, N};
        _ -> throw({reject, non_regular_dependency})
    end.

pin(Root, {Path, Mode, Oid, Size}, Source, SourceSha) ->
    Bytes = git(Root, ["cat-file", "blob", Oid]),
    require(byte_size(Bytes) =:= Size, invalid_blob),
    Hash = binary:encode_hex(crypto:hash(sha256, Bytes), lowercase),
    require(Path =/= Source orelse Hash =:= SourceSha, stale_source),
    [<<"git/", Mode/binary, "/", Path/binary>>, Hash].

git(Root, Args) ->
    case ecai_repair_git:run(Root, ["--no-replace-objects", "--literal-pathspecs",
                                    "--no-optional-locks" | Args], 15000) of
        {ok, Bytes} -> Bytes;
        _ -> throw({reject, git_unavailable})
    end.
