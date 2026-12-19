%% Prepare Rebar inputs from trusted main. Only an explicit deps --fetch
%% enables networking, in a seed with two committed files and no checkout.
-module(erm_work_deps).
-include_lib("kernel/include/file.hrl").
-export([prepare/2, lookup/2, validate/1, copy_sources/2]).
-ifdef(TEST).
-export([collect/4, sandbox/2, fingerprint/1, publish/4, selected/1, inputs/2, cache/2,
         resolution_ok/2]).
-endif.

-import(erm_work_os, [require/2, realpath/1]).
-import(filename, [join/2]).
-define(HINT, <<" Run erm work deps --fetch from trusted main.">>).
-define(REQUIRED, [<<"meck">>, <<"ct_helper">>, <<"erlfmt">>, <<"pc">>, <<"rebar3_pkg">>]).

prepare(Repo, Fetch) ->
    Main = erm_work_git:oid(Repo, <<"refs/heads/main">>),
    require(Main =/= <<>>, <<"Local main is missing">>),
    require(Fetch orelse erm_work_git:git(Repo, ["branch", "--show-current"]) =:= <<"main">>,
            <<"Use the trusted main checkout for local _build sources">>),
    Inputs = inputs(Repo, Main),
    require(Inputs =/= undefined, <<"Expected committed rebar.config and rebar.lock on main">>),
    Apps = erm_work_git:raw(Repo, ["ls-tree", "-d", "-z", "--name-only", <<Main/binary, ":apps">>]),
    Base = cache(Repo, Inputs),
    ok = erm_work_os:mkdir(Base),
    Tmp = join(Base, erm_work_os:key()),
    new_dir(Tmp),
    try
        Source = case Fetch of
            true ->
                Seed = seed(Tmp, <<"fetch">>, Inputs),
                resolve(Seed, true),
                Seed;
            false -> Repo
        end,
        Bundle = join(Tmp, <<"bundle">>),
        Deps = join(Bundle, <<"sources">>),
        new_dir(Bundle),
        new_dir(Deps),
        Found = collect(Source, Deps, maps:get(<<"rebar.lock">>, Inputs),
                        binary:split(Apps, <<0>>, [global])),
        %% Rebar may write into its checkouts. Never give it writable access
        %% to the sources we will actually publish.
        Check = seed(Tmp, <<"check">>, Inputs),
        Checkouts = join(Check, <<"_checkouts">>),
        copy_sources(Deps, Checkouts),
        ok = erm_work_verify:ensure_ebins(Checkouts),
        resolve(Check, false),
        publish(Base, Tmp, Main, Found)
    after
        file:del_dir_r(Tmp)
    end.

lookup(Repo, Commit) ->
    case os:getenv("ERM_WORK_DEPS") of
        V when is_list(V), V =/= [] ->
            Path = unicode:characters_to_binary(V),
            ok = validate(Path),
            Path;
        _ ->
            case inputs(Repo, Commit) of
                undefined -> undefined;
                Inputs -> selected(cache(Repo, Inputs))
            end
    end.

inputs(Repo, Commit) ->
    Names = [<<"rebar.config">>, <<"rebar.lock">>],
    Raw = erm_work_git:raw(Repo, ["ls-tree", "-z", Commit, "--" | Names]),
    case binary:split(Raw, <<0>>, [global, trim]) of
        [_, _] = Rows ->
            lists:foreach(fun(Row) ->
                require(matches(Row, <<"^100(644|755) blob ">>),
                        <<"Expected regular Rebar configuration files">>)
            end, Rows),
            maps:from_list([{N, erm_work_git:raw(Repo, ["cat-file", "blob",
                                                       <<Commit/binary, ":", N/binary>>])} || N <- Names]);
        _ -> undefined
    end.

cache(Repo, #{<<"rebar.config">> := Config, <<"rebar.lock">> := Lock}) ->
    %% The shared Git directory is identical in main and linked worktrees.
    Common = erm_work_git:common(Repo),
    Key = erm_work_os:digest([Common, 0, Config, 0, Lock]),
    State = erm_work_os:state(),
    require(not lists:member(<<"..">>, filename:split(State)), <<"Use an absolute XDG_STATE_HOME without ..">>),
    Path = canonical_parent(filename:join([State, <<"erm/rebar-inputs">>, Key])),
    require(not lists:prefix(filename:split(Repo), filename:split(Path)) andalso
            not lists:prefix(filename:split(Common), filename:split(Path)),
            <<"Keep XDG_STATE_HOME outside the checkout">>),
    Path.

canonical_parent(Path) ->
    case file:read_link_info(Path) of
        {error, enoent} -> join(canonical_parent(filename:dirname(Path)), filename:basename(Path));
        _ -> realpath(Path)
    end.

publish(Base, Tmp, Main, Found) ->
    Bundle = join(Tmp, <<"bundle">>),
    Hash = fingerprint(join(Bundle, <<"sources">>)),
    Label = <<Hash/binary, "-", (erm_work_os:key())/binary>>,
    Dest = join(Base, Label),
    Report = #{<<"main">> => Main, <<"digest">> => Hash, <<"apps">> => Found},
    write(join(Bundle, <<"manifest.json">>), json:encode(Report), 8#600),
    ok = file:rename(Bundle, Dest),
    ok = erm_work_os:atomic_write(join(Base, <<"ready">>), Label),
    Report#{<<"sources">> => join(Dest, <<"sources">>)}.

selected(Base) ->
    case file:read_link_info(Base) of
        {ok, #file_info{type = directory, uid = Owner, mode = Mode}} ->
            require(Owner =:= erm_work_os:uid() andalso Mode band 8#077 =:= 0,
                    <<"Dependency cache must be private and user-owned">>);
        _ -> require(false, [<<"No prepared dependencies for these Rebar inputs.">>, ?HINT])
    end,
    Label = optional(Base, <<"ready">>),
    require(matches(Label, <<"^[0-9a-f]{64}-[0-9a-f]{32}\\z">>),
            [<<"No prepared dependencies for these Rebar inputs.">>, ?HINT]),
    <<Expected:64/binary, _/binary>> = Label,
    Dir = join(Base, Label),
    Sources = join(Dir, <<"sources">>),
    require(kind(Dir) =:= directory andalso kind(Sources) =:= directory andalso
            fingerprint(Sources) =:= Expected,
            [<<"Prepared dependencies changed.">>, ?HINT]),
    Sources.

seed(Tmp, Name, Inputs) ->
    Dir = join(Tmp, Name),
    new_dir(Dir),
    maps:foreach(fun(N, Data) -> write(join(Dir, N), Data, 8#600) end, Inputs),
    Dir.

resolve(Dir, Online) ->
    {Code, Output} = erm_work_os:run(<<"/usr/bin/bwrap">>, sandbox(Dir, Online),
                                     #{cwd => Dir, timeout => 1200000, max => 4 bsl 20}),
    Size = min(6000, byte_size(Output)),
    Phase = case Online of true -> <<"Isolated dependency fetch">>; false -> <<"Offline dependency check">> end,
    require(resolution_ok(Code, Output),
            [Phase, <<" failed. The previous selection is unchanged.\n">>,
             binary:part(Output, byte_size(Output), -Size)]).

%% Rebar loads project plugins before dependency verification. During
%% verification it also tries optional tools declared by third-party apps.
%% Permit only known non-build tools in that later phase, on success.
resolution_ok(0, Output) ->
    [Startup | Later] = re:split(Output, <<"^(?:===> )?Verifying dependencies\\.\\.\\.\\r?$">>,
                                 [multiline, {parts, 2}, {return, binary}]),
    Errors = [<<"Errors loading plugin">>, <<"Failed to update package">>],
    binary:match(Startup, Errors) =:= nomatch andalso
    binary:match(Output, <<"Package not found in any repo:">>) =:= nomatch andalso
    lists:all(fun(Log) ->
        Remaining = re:replace(Log,
            <<"(?:Errors loading plugin|Failed to update package)\\s+\\{?\\s*"
              "(?:rebar3_lint|rebar3_hex|eqc_rebar|rebar3_auto|rebar3_run|rebar3_ex_doc|coveralls)"
              "(?=[\\s,.}]|$)">>, <<>>, [global, {return, binary}]),
        binary:match(Remaining, Errors) =:= nomatch
    end, Later);
resolution_ok(_, _) -> false.

sandbox(Dir, Online) ->
    Sys = lists:append([["--ro-bind-try", P, P] || P <- ["/usr/bin", "/usr/lib", "/usr/lib64",
                                                          "/usr/libexec", "/usr/include", "/usr/share"]]),
    Links = lists:append([["--symlink", "usr/" ++ N, "/" ++ N] || N <- ["bin", "lib", "lib64"]]),
    Network = case Online of
        true -> ["--share-net" | trust_files()];
        false -> ["--setenv", "REBAR_OFFLINE", "1"]
    end,
    ["--unshare-all", "--unshare-user", "--disable-userns", "--new-session", "--die-with-parent",
     "--cap-drop", "ALL", "--clearenv", "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp",
     "--dir", "/home/builder", "--bind", Dir, "/seed", "--chdir", "/seed"] ++
    Sys ++ Links ++ Network ++
    ["--setenv", "HOME", "/home/builder", "--setenv", "USER", "builder", "--setenv", "LANG", "C.UTF-8",
     "--setenv", "PATH", "/usr/bin:/bin", "--setenv", "GIT_TERMINAL_PROMPT", "0",
     "--setenv", "GIT_CONFIG_NOSYSTEM", "1", "--setenv", "ERL_FLAGS", "+S 4:4",
     "--setenv", "ERM_NATIVE_VOICE", "0", "--setenv", "REBAR_COLOR", "none",
     "--", "/usr/bin/rebar3", "as", "test", "get-deps"].

trust_files() ->
    Paths = [<<"/etc/hosts">>, <<"/etc/resolv.conf">>, <<"/etc/nsswitch.conf">>,
             <<"/etc/ssl/certs">>, <<"/etc/ca-certificates/extracted">>, <<"/etc/ssl/cert.pem">>],
    Bundle = <<"/etc/ssl/certs/ca-certificates.crt">>,
    lists:append([["--ro-bind", realpath(P), P] || P <- Paths, filelib:is_file(P)]) ++
    case filelib:is_regular(Bundle) of
        true -> ["--ro-bind", realpath(Bundle), "/ca-bundle.crt", "--setenv", "GIT_SSL_CAINFO",
                 "/ca-bundle.crt", "--setenv", "SSL_CERT_FILE", "/ca-bundle.crt"];
        false -> []
    end.

%% Parse known lock forms as bytes. Never evaluate Rebar terms on the host
%% or intern package names as atoms.
pins(Lock) ->
    Rx = <<"\\{<<\"([\\w.-]+)\">>,\\s*\\{(?:pkg,\\s*<<\"([^\"]+)\">>,\\s*<<\"([^\"]+)\">>"
           "|git,\\s*\"[^\"]+\",\\s*\\{ref,\\s*\"([a-f0-9]+)\"\\})">>,
    case re:run(Lock, Rx, [global, {capture, [1,2,3,4], binary}]) of
        nomatch -> {#{}, #{}};
        {match, Rows} ->
            {maps:from_list([{N, {V, Ref}} || [N, _, V, Ref] <- Rows]),
             maps:from_list([{P, N} || [N, P, _, _] <- Rows, P =/= <<>>])}
    end.

collect(Source, Target, Lock, Apps) ->
    {Pins, Aliases} = pins(Lock),
    Folders = [<<"test/lib">>, <<"default/lib">>, <<"default/plugins">>, <<"test/plugins">>],
    Deps = [{maps:get(N, Aliases, N), join(P, N)} || D <- Folders,
            {ok, P} <- [directory(Source, <<"_build/", D/binary>>)],
            N <- names(P), matches(N, <<"^[a-zA-Z0-9_][a-zA-Z0-9_.-]*\\z">>),
            kind(join(P, N)) =:= directory],
    {Found, Bad} = lists:foldl(fun({Name, Dir}, {Done, Rejected} = Acc) ->
        require(matches(Name, <<"^[a-zA-Z0-9_][a-zA-Z0-9_.-]*\\z">>), <<"Invalid dependency name">>),
        case maps:is_key(Name, Done) orelse lists:member(Name, Apps) of
            true -> Acc;
            false ->
                case stage(Name, Dir, join(Target, Name), maps:get(Name, Pins, {<<>>, <<>>})) of
                    skip -> Acc;
                    mismatch -> {Done, [Name | Rejected]};
                    {ok, V} -> {Done#{Name => V}, Rejected}
                end
        end
    end, {#{}, []}, Deps),
    Missing = lists:usort(Bad ++ ?REQUIRED) -- maps:keys(Found),
    require(Missing =:= [], [<<"Missing or mismatched dependency sources: ">>,
                            lists:join(<<", ">>, Missing), <<".">>, ?HINT]),
    Found.

stage(Name, Dir, Dest, {Version, Ref}) ->
    Source = <<"src/", Name/binary, ".app.src">>,
    Ebin = <<"ebin/", Name/binary, ".app">>,
    Specs = [Source, <<Source/binary, ".script">>, Ebin],
    case [{S, B} || S <- Specs, B <- [optional(Dir, S)], B =/= <<>>] of
        [] -> skip;
        [{Spec, Info} | _] ->
            Expected = case Name of <<"meck">> -> <<"1.0.0">>; _ -> Version end,
            Hex = capture(optional(Dir, <<"hex_metadata.config">>),
                          <<"\\{\\s*<<\"version\">>\\s*,\\s*<<\"([^\"]+)\">>">>),
            Vsn = capture(Info, <<"\\{\\s*vsn\\s*,\\s*\"([^\"]+)\"">>),
            Release = first([Hex, Vsn, <<>>]),
            Sha = capture(revision(Dir), <<"^([a-f0-9]{40}|[a-f0-9]{64})\\z">>),
            case (Ref =:= <<>> orelse Sha =:= Ref) andalso
                 (Expected =:= <<>> orelse Expected =:= Release) andalso
                 kind(join(Dir, <<"src">>)) =:= directory of
                false -> mismatch;
                true ->
                    copy_tree(Dir, Dest, filter),
                    case Spec =:= Ebin of
                        true ->
                            require(not private_key(Info), <<"Unexpected key in application descriptor">>),
                            write(join(Dest, Source), Info, 8#600);
                        false -> require(kind(join(Dest, Spec)) =:= regular,
                                         [<<"Missing application descriptor for ">>, Name])
                    end,
                    {ok, first([Sha, Release, <<"unversioned">>])}
            end
    end.

%% Do not invoke Git inside a dependency controlled by a downloaded plugin.
revision(Dir) ->
    case string:trim(optional(Dir, <<".git/HEAD">>)) of
        <<"ref: ", Ref/binary>> ->
            case matches(Ref, <<"^refs/[A-Za-z0-9./_-]+\\z">>) andalso
                 binary:match(Ref, <<"..">>) =:= nomatch of
                true ->
                    Loose = string:trim(optional(Dir, <<".git/", Ref/binary>>)),
                    Packed = binary:split(optional(Dir, <<".git/packed-refs">>), <<"\n">>, [global]),
                    Hashes = [H || Line <- Packed, [H, Key] <- [binary:split(Line, <<" ">>)], Key =:= Ref],
                    first([Loose | Hashes] ++ [<<>>]);
                false -> <<>>
            end;
        Sha -> Sha
    end.

first([<<>> | Rest]) when Rest =/= [] -> first(Rest);
first([Head | _]) -> Head.

matches(Data, Pattern) -> re:run(Data, Pattern, [{capture, none}]) =:= match.

capture(Data, Pattern) ->
    case re:run(Data, Pattern, [{capture, [1], binary}]) of
        {match, [Value]} -> Value;
        nomatch -> <<>>
    end.

%% Inspect each parent without following links from either _build or a seed.
directory(Root, Path) ->
    lists:foldl(fun
        (_, missing) -> missing;
        (Part, {ok, Parent}) ->
            Child = join(Parent, Part),
            case kind(Child) of directory -> {ok, Child}; _ -> missing end
    end, {ok, Root}, filename:split(Path)).

optional(Root, Path) ->
    File = join(Root, Path),
    case directory(Root, filename:dirname(Path)) =/= missing andalso kind(File) =:= regular of
        true -> read(File);
        false -> <<>>
    end.

kind(Path) ->
    case file:read_link_info(Path) of
        {ok, Info} -> Info#file_info.type;
        _ -> missing
    end.

names(Path) ->
    {ok, Names} = file:list_dir_all(Path),
    lists:sort([begin
        Name = unicode:characters_to_binary(N),
        require(is_binary(Name), <<"Invalid UTF-8 dependency path">>),
        Name
    end || N <- Names]).

new_dir(Path) ->
    ok = file:make_dir(Path),
    ok = file:change_mode(Path, 8#700).

read(File) ->
    {ok, #file_info{type = regular, size = Size}} = file:read_link_info(File),
    require(Size =< 128 bsl 20, <<"Oversized dependency file">>),
    {ok, Data} = file:read_file(File),
    Data.

write(File, Data, Mode) ->
    ok = file:write_file(File, Data, [exclusive]),
    ok = file:change_mode(File, Mode).

private_key(Data) ->
    matches(Data, <<"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----">>).

exclude(<<".", _/binary>>) -> true;
exclude(Name) ->
    lists:member(Name, [<<"_build">>, <<"_checkouts">>, <<"ebin">>, <<"logs">>, <<"log">>,
                        <<"node_modules">>, <<"__pycache__">>, <<"erl_crash.dump">>,
                        <<"rebar3.crashdump">>, <<"credentials">>]) orelse
    matches(string:lowercase(Name), <<"\\.(key|p12|jks|cookie|beam|so|dylib|o|pyc|pfx)\\z">>).

copy_sources(From, To) ->
    require(kind(From) =:= directory, <<"Expected an offline dependency directory">>),
    copy_tree(From, To, strict).

copy_tree(From, To, Action) ->
    new_dir(To),
    lists:foreach(fun(N) ->
        Source = join(From, N),
        Dest = join(To, N),
        case Action =:= filter andalso exclude(N) of
            true -> ok;
            false ->
                require(string:lowercase(N) =/= <<".git">>, <<"Dependencies must exclude Git metadata">>),
                copy_entry(kind(Source), Source, Dest, Action)
        end
    end, names(From)).

copy_entry(directory, Source, Dest, Action) -> copy_tree(Source, Dest, Action);
copy_entry(regular, Source, Dest, Action) ->
    Data = read(Source),
    case Action =:= filter andalso private_key(Data) of
        true -> ok;
        false -> write(Dest, Data, mode(Source))
    end;
copy_entry(_, _, _, filter) -> ok;
copy_entry(_, _, _, strict) -> throw({work_error, <<"Dependencies must exclude links and devices">>}).

mode(File) ->
    {ok, Info} = file:read_link_info(File),
    case Info#file_info.mode band 8#111 of 0 -> 8#600; _ -> 8#700 end.

validate(Path) ->
    require(filename:pathtype(Path) =:= absolute andalso kind(Path) =:= directory andalso
            realpath(Path) =:= Path, <<"Expected an absolute dependency directory without links">>),
    _ = fingerprint(Path),
    ok.

fingerprint(Root) ->
    erm_work_os:digest(tree(Root)).

tree(Dir) ->
    [begin
        Path = join(Dir, N),
        require(string:lowercase(N) =/= <<".git">>, <<"Offline dependencies must exclude Git metadata">>),
        Hash = case kind(Path) of
            directory -> [0, erm_work_os:digest(tree(Path))];
            regular -> [1, integer_to_binary(mode(Path)), erm_work_os:digest(read(Path))];
            _ -> throw({work_error, <<"Offline dependencies must exclude links and devices">>})
        end,
        [N, 0, Hash]
    end || N <- names(Dir)].
