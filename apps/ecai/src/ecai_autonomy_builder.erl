%% Separate unprivileged systemd build worker; never loaded from candidate code.
-module(ecai_autonomy_builder).
-export([main/1, run/2, recipe_hash/1]).

main([Job]) ->
    case file:consult("/etc/damage-autonomy/build.config") of
        {ok, [Config]} when is_map(Config) ->
            case run(Job, Config) of
                {ok, _} -> halt(0);
                {error, Why} -> io:format(standard_error, "Build failed: ~p~n", [Why]), halt(1)
            end;
        _ -> halt(2)
    end;
main(_) -> halt(2).

recipe_hash(Config) -> hex(crypto:hash(sha256, term_to_binary(Config, [deterministic]))).

run(Job0, Config) ->
    try
        Job = bin(Job0), true = valid_hash(Job),
        Root = filename:absname(str(maps:get(spool, Config))),
        Dir = filename:join(Root, str(Job)),
        {ok, Bin} = file:read_file(filename:join(Dir, "request.term")),
        true = byte_size(Bin) < 65536,
        #{schema := 1, job := Job, commit := Commit, recipe_sha256 := Recipe,
          run_ct := RunCT} = binary_to_term(Bin, [safe]),
        Recipe = recipe_hash(Config),
        true = is_boolean(RunCT), true = valid_oid(Commit),
        Work = filename:join(Dir, "source"),
        Git = maps:get(git, Config), Rebar = maps:get(rebar3, Config),
        Timeout = maps:get(timeout_ms, Config),
        Deadline = erlang:monotonic_time(millisecond) + Timeout,
        Env = maps:get(env, Config, []),
        Opts = #{cwd => Work, env => Env, max_output_bytes => 16777216},
        {ok, Head} = ecai_autonomy_command:run(Git, ["rev-parse", "HEAD"], Opts),
        Commit = trim(Head),
        Steps0 = [{<<"compile">>, ["compile"]}, {<<"eunit">>, ["eunit"]}],
        Steps = Steps0 ++ case RunCT of true -> [{<<"ct">>, ["ct"]}]; false -> [] end
                      ++ [{<<"release">>, ["as", str(maps:get(profile, Config, <<"prod">>)), "tar"]}],
        Checks = [step(Name, Rebar, Args, Opts, Deadline, Dir) || {Name, Args} <- Steps],
        {ok, CommitOut} = ecai_autonomy_command:run(Git, ["rev-parse", "HEAD"], Opts),
        Commit = trim(CommitOut),
        {ok, <<>>} = ecai_autonomy_command:run(Git,
            ["status", "--porcelain", "--untracked-files=no"], Opts),
        ReleaseDir = str(maps:get(release_dir, Config)),
        true = safe_relative(ReleaseDir),
        true = filelib:is_dir(filename:join(Work, ReleaseDir)),
        Artifact = filename:join(Dir, "release.tar.gz"),
        %% Dereference relx links while packaging; installer permits regular files
        %% and directories only. Fixed argv, with no candidate command text.
        Tar = maps:get(tar, Config, <<"/usr/bin/tar">>),
        TarCheck = step(<<"package">>, Tar,
             ["--dereference", "--hard-dereference", "-czf", Artifact,
              "-C", filename:join(Work, ReleaseDir), "."], Opts, Deadline, Dir),
        {ok, LockBytes} = file:read_file(filename:join(Work, "rebar.lock")),
        {ok, RebarVersion} = ecai_autonomy_command:run(Rebar, ["--version"], Opts),
        Platform = #{os => atom_to_binary(element(2, os:type()), utf8),
                     arch => bin(erlang:system_info(system_architecture)),
                     otp => bin(erlang:system_info(otp_release)),
                     nif_abi => bin(erlang:system_info(nif_version))},
        Platform = maps:get(platform, Config),
        %% The activation service validates archive contents and signatures again.
        {ok, ArtifactBytes} = file:read_file(Artifact),
        Result = #{schema => 1, job => Job, commit => Commit, recipe_sha256 => Recipe,
            artifact_relative => bin(filename:absname(Artifact)),
            builder => maps:get(identity,Config,<<"damage-build@local">>),
            platform => Platform, lock_sha256 => hex(crypto:hash(sha256,LockBytes)),
            toolchain => #{otp => bin(erlang:system_info(otp_release)),
                           erts => bin(erlang:system_info(version)), rebar => trim(RebarVersion)},
            artifact_sha256 => hex(crypto:hash(sha256, ArtifactBytes)),
            artifact_size => byte_size(ArtifactBytes), checks => Checks ++ [TarCheck]},
        ok = save(filename:join(Dir, "result.term"), Result),
        {ok, Result}
    catch throw:Why -> {error, Why}; Class:Why -> {error, {builder_failed, Class, Why}} end.

step(Name, Exe, Args, Opts, Deadline, Dir) ->
    Left = Deadline - erlang:monotonic_time(millisecond),
    case Left > 0 of false -> throw(build_deadline); true -> ok end,
    case ecai_autonomy_command:run(Exe, Args, Opts#{timeout_ms => Left}) of
        {ok, Output} ->
            Hash = hex(crypto:hash(sha256, Output)),
            Log = filename:join(Dir, str(Name) ++ ".log"),
            ok = file:write_file(Log, Output),
            #{name => Name, status => <<"passed">>, exit_status => 0, evidence_sha256 => Hash};
        {error, Why} -> throw({stage_failed, Name, Why})
    end.

save(Path, Term) ->
    Tmp = Path ++ ".tmp", {ok, F} = file:open(Tmp, [write,binary,raw]),
    try ok = file:write(F, term_to_binary(Term, [deterministic])), ok = file:sync(F)
    after file:close(F) end,
    ok = file:change_mode(Tmp, 8#640),
    file:rename(Tmp, Path).
safe_relative(P) -> filename:pathtype(P) =:= relative andalso
    not lists:member("..", filename:split(P)).
valid_hash(B) -> byte_size(B) =:= 64 andalso hexchars(B).
valid_oid(B) -> is_binary(B) andalso (byte_size(B) =:= 40 orelse byte_size(B) =:= 64) andalso hexchars(B).
hexchars(B) -> lists:all(fun(C) -> (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) end, binary_to_list(B)).
hex(B) -> iolist_to_binary([io_lib:format("~2.16.0b",[N]) || <<N>> <= B]).
trim(B) -> unicode:characters_to_binary(string:trim(B)).
str(B) when is_binary(B) -> binary_to_list(B); str(L) when is_list(L) -> L.
bin(B) when is_binary(B) -> B; bin(L) when is_list(L) -> unicode:characters_to_binary(L);
bin(A) when is_atom(A) -> atom_to_binary(A,utf8).
