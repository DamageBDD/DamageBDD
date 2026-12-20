%% Phase 1. One optional dependency pack per trusted source generation and
%% profile. A candidate can read a private copy. It can never publish a pack.
-module(erm_work_build_cache).
-include_lib("kernel/include/file.hrl").
-export([warm/2, prepare/5]).
-ifdef(TEST).
-export([seed/6, restore/6, identity/5, toolchain/2, command/1]).
-endif.
-import(filename, [join/2]).
-import(erm_work_os, [require/2, digest/1, checkpoint/0]).
-define(MAX_BYTES, (128 bsl 20)).
-define(MAX_FILE, (16 bsl 20)).
-define(MAX_COUNT, 20000).
-record(pack, {count=0, bytes=0, entries=[], gzip=0, skipped=0, first = <<>>}).

warm(Repo, Profile) ->
    require(no_override(), "Unset ERM_WORK_DEPS to warm the trusted dependency cache."),
    Main = erm_work_git:oid(Repo, <<"refs/heads/main">>),
    require(Main =/= <<>>, "Missing local main"),
    Deps = erm_work_deps:lookup(Repo, Main),
    require(Deps =/= undefined, "Expected committed rebar.config and rebar.lock on main"),
    seed(Repo, Main, Deps, Profile, fun toolchain/0, fun sandbox_compile/2).

command(<<"compile">>) -> ["compile","--deps_only"];
command(<<"eunit">>) -> ["as","test","compile","--deps_only"].

build_dir(<<"compile">>) -> <<"_build/default/checkouts">>;
build_dir(<<"eunit">>) -> <<"_build/test/checkouts">>.

sandbox_compile(Work, Args) ->
    erm_work_os:run(<<"/usr/bin/bwrap">>, erm_work_deps:compile_sandbox(Work, Args),
                    #{cwd => Work, timeout => 1200000, max => 8 bsl 20}).

%% The callback is fixed to sandbox_compile in production. Tests can exercise
%% real Rebar on trusted fixtures without giving the verifier a host fallback.
seed(Repo, Main, Deps, Profile, Tools, Runner) ->
    Start = erlang:monotonic_time(millisecond),
    require(Main =:= erm_work_git:oid(Repo, <<"refs/heads/main">>), "Only main may warm dependencies"),
    Dir = filename:dirname(Deps),
    SourceId = source_id(Deps),
    Inputs = erm_work_deps:inputs(Repo, Main),
    ToolId = tool_id(Tools),
    Key = identity(Repo, Main, SourceId, Profile, ToolId),
    Temp = join(Dir, <<".warming-", (erm_work_os:key())/binary>>),
    ok = erm_work_os:mkdir(Temp),
    try
        maps:foreach(fun(Name, Data) ->
            ok = file:write_file(join(Temp, Name), Data, [exclusive])
        end, Inputs),
        Checkouts = join(Temp, <<"_checkouts">>),
        ok = erm_work_deps:copy_sources(Deps, Checkouts),
        require(erm_work_deps:fingerprint(Checkouts) =:= SourceId,
                "Dependency sources changed while preparing the build"),
        ok = erm_work_verify:ensure_ebins(Checkouts),
        {Status, Output} = Runner(Temp, command(Profile)),
        require(erm_work_deps:resolution_ok(Status, Output),
                [<<"Offline dependency compilation failed. Previous pack unchanged.\n">>,
                 binary:part(Output,byte_size(Output),-min(4096,byte_size(Output)))]),
        checkpoint(),
        #pack{count=Count,bytes=Size,entries=Entries,gzip=Gzip,skipped=Skipped,first=First} =
            collect(Temp, Profile, Deps),
        require(Count > 0, ["Rebar produced no eligible checkout BEAMs. ",
                            case First of <<>> -> []; _ -> ["First skipped ",First,". "] end,
                            "Previous pack unchanged. Source-only verification remains available."]),
        require(Main =:= erm_work_git:oid(Repo, <<"refs/heads/main">>), "Main changed during compilation"),
        require(tool_id(Tools) =:= ToolId, "Build tools changed during compilation"),
        require(erm_work_deps:fingerprint(Deps) =:= SourceId, "Dependency sources changed during compilation"),
        %% Length-prefixed records keep arbitrary Erlang terms and archive
        %% paths away from the host. A single rename publishes index and data.
        Body = [<<Count:32>>, Entries],
        Hash = crypto:hash(sha256,[Key,Body]),
        checkpoint(),
        ok = erm_work_os:atomic_write(pack(Dir,Profile), [<<"EWBC",1>>,Key,Hash,Body]),
        #{<<"profile">> => Profile, <<"main">> => Main, <<"key">> => Key,
          <<"beams">> => Count, <<"bytes">> => Size,
          <<"gzip_beams">> => Gzip, <<"skipped_beams">> => Skipped, <<"first_skipped">> => First,
          <<"elapsed_ms">> => erlang:monotonic_time(millisecond)-Start}
    after file:del_dir_r(Temp) end.

no_override() -> os:getenv("ERM_WORK_DEPS", "") =:= "".

pack(Dir, <<"compile">>) -> join(Dir, <<"ecai-compile-v1.pack">>);
pack(Dir, <<"eunit">>) -> join(Dir, <<"ecai-eunit-v1.pack">>).

%% lookup/2 has already authenticated the entire selected source tree against
%% this generation label. An explicit alternate source never qualifies.
source_id(Deps) ->
    <<"sources">> = filename:basename(Deps),
    Dir = filename:dirname(Deps),
    ok = private(Dir,directory),
    <<Id:64/binary,"-",Nonce:32/binary>> = filename:basename(Dir),
    true = valid_hex(Id) andalso valid_hex(Nonce),
    Id.

valid_hex(B) -> re:run(B, <<"^[0-9a-f]+\\z">>, [{capture,none}]) =:= match.

private(Path, Type) ->
    Owner = erm_work_os:uid(),
    {ok,#file_info{type=Type, uid=Owner, mode=Mode, links=Links}} = file:read_link_info(Path),
    true = Mode band 8#077 =:= 0 andalso (Type =:= directory orelse Links =:= 1),
    ok.

%% The system Rebar runs against /usr, which can differ from the desktop VM.
%% Take the fast path for an unprimed source generation before reading tools.
toolchain() ->
    toolchain(<<"/usr/bin">>, [<<"/usr/lib/erlang">>, <<"/usr/lib64/erlang">>]).

tool_id(Reader) when is_function(Reader,0) -> Reader();
tool_id(Id) when is_binary(Id) -> Id.

toolchain(Bin, Roots) ->
    Files = [join(Bin,N) || N <- [<<"rebar3">>,<<"erl">>,<<"escript">>]],
    Patterns = ["erts-*/bin/beam.smp","lib/compiler-*/ebin/*.beam","lib/*/include/*.hrl",
                "releases/*/OTP_VERSION"],
    Matches = [lists:usort([list_to_binary(F) || Root <- Roots,
             F <- filelib:wildcard(filename:join(binary_to_list(Root), Pat))]) || Pat <- Patterns],
    [Emulators, Compilers | _] = Matches,
    require(Emulators =/= [] andalso Compilers =/= [],
            "Cannot identify system Erlang under /usr/lib or /usr/lib64"),
    digest([begin
        checkpoint(),
        case file:open(F,[raw,binary,read]) of
            {ok,IO} ->
                try [F,0,hash_file(IO,crypto:hash_init(sha256))]
                after file:close(IO) end;
            _ -> require(false,["Cannot fingerprint build tool ",F])
        end
    end || F <- Files ++ lists:append(Matches)]).

hash_file(IO,State) ->
    case file:read(IO, 256 bsl 10) of
        eof -> crypto:hash_final(State);
        {ok,Chunk} -> hash_file(IO,crypto:hash_update(State,Chunk));
        {error,_} -> require(false,"Cannot read build tool")
    end.

%% Rebar configuration is data here. Never consult or run a candidate script
%% in the Workbench VM. App metadata guards discovery changes across commits.
identity(Repo, Commit, SourceId, Profile, Tools) ->
    Listing = erm_work_git:raw(Repo,["ls-tree","-rz","--full-tree",Commit]),
    Meta = lists:filtermap(fun(Row) ->
        [Attr,Name] = binary:split(Row, <<"\t">>),
        case binary:split(Name, <<"/">>, [global]) of
            [X|_] when X =:= <<"_build">>; X =:= <<"_checkouts">>;
                       X =:= <<"rebar.config.script">> ->
                require(false, "Tracked build outputs or a root config script require a clean build");
            _ ->
                case re:run(Name,<<"(^|/)(rebar[.](config|lock)([.]script)?|[^/]+[.](app[.]src([.]script)?|hrl))$">>,
                            [{capture,none}]) of
                    match -> {true,{Name,Attr}};
                    nomatch -> false
                end
        end
    end,binary:split(Listing,<<0>>,[global,trim])),
    digest(ecai_index_job_codec:canonical_binary(#{
        schema => <<"erm-ecai-dependencies/v1">>, sources => SourceId, tools => Tools,
        root => <<"/build">>, profile => Profile, args => command(Profile),
        platform => list_to_binary(erlang:system_info(system_architecture)),
        environment => [<<"ERM_NATIVE_VOICE=0">>,<<"REBAR_OFFLINE=1">>,<<"ERL_FLAGS=+S 4:4">>],
        metadata => Meta})).

%% Build only from the already validated, selected snapshot. Do not consult
%% a previous generation if the current one is empty or damaged.
prepare(_, _, undefined, _, _) -> {miss,no_dependencies};
prepare(Repo, Commit, Deps, Profile, Dest) ->
    case {no_override(),os:getenv("ERM_WORK_BUILD_CACHE","1")} of
        {false,_} -> {miss,override};
        {_, "1"} -> restore(Repo, Commit, Deps, Profile, fun toolchain/0, Dest);
        _ -> {miss,disabled}
    end.

restore(Repo, Commit, Deps, Profile, Tools, Dest) ->
    try
        Id = source_id(Deps),
        File = pack(filename:dirname(Deps),Profile),
        case file:read_link_info(File) of
            {error,enoent} -> {miss,not_warmed};
            {ok,#file_info{type=regular,size=N}} when N =< ?MAX_BYTES ->
                ok = private(File,regular),
                ToolId = tool_id(Tools),
                Key = identity(Repo,Commit,Id,Profile,ToolId),
                {ok,Data} = file:read_file(File),
                case Data of
                    <<"EWBC",1,Key:64/binary,Hash:32/binary,Body/binary>> ->
                        true = crypto:hash(sha256,[Key,Body]) =:= Hash,
                        <<Count:32,Payload/binary>> = Body,
                        true = Count > 0 andalso Count =< ?MAX_COUNT,
                        unpack(Dest,Deps,Id,Count,Payload);
                    <<"EWBC",1,_:64/binary,_/binary>> -> {miss,incompatible};
                    _ -> {miss,invalid}
                end;
            _ -> {miss,invalid}
        end
    catch
        throw:{work_cancelled,_}=Stop -> throw(Stop);
        throw:{work_error,_} -> {miss,ineligible};
        error:_ -> {miss,invalid}
    end.

unpack(Dest, Deps, Id, Count, Data) ->
    ok = file:make_dir(Dest),
    try
        ok = file:change_mode(Dest,8#700),
        ok = file:write_file(join(Dest,<<"sources.sha256">>),Id,[exclusive]),
        Out = join(Dest,<<"checkouts">>),
        ok = file:make_dir(Out),
        Bytes = unpack_files(Count,Data,Deps,Out,0),
        {hit,Count,Bytes}
    catch C:R:S ->
        file:del_dir_r(Dest),
        erlang:raise(C,R,S)
    end.

unpack_files(0,<<>>,_,_,Bytes) -> Bytes;
unpack_files(N,<<A:16,M:16,S:32,App:A/binary,Mod:M/binary,B:S/binary,Rest/binary>>,Deps,Out,Bytes)
        when N > 0, S =< ?MAX_FILE ->
    checkpoint(),
    true = name(App) andalso name(Mod) andalso beam_format(B) =/= invalid,
    true = regular(join(Deps,<<App/binary,"/src/",Mod/binary,".erl">>)),
    File = join(Out,<<App/binary,"/ebin/",Mod/binary,".beam">>),
    ok = filelib:ensure_dir(File),
    ok = file:write_file(File,B,[exclusive]),
    unpack_files(N-1,Rest,Deps,Out,Bytes+S).

%% Accept only the normal compiler layout. Rebar re-creates the links, .app
%% descriptors and DAG itself. Never load these bytes in the host VM.
collect(Work, Profile, Deps) ->
    Checkouts = join(Work,<<"_checkouts">>),
    Base = build_dir(Profile),
    true = directories(Work,filename:split(Base)),
    true = directories(Work,[<<"_checkouts">>]),
    {ok,Names} = file:list_dir(Deps),
    lists:foldl(fun(App0,Acc) ->
        App = unicode:characters_to_binary(App0),
        checkpoint(),
        case name(App) andalso directories(join(Work,Base),[App,<<"ebin">>])
             andalso eligible(join(Deps,App),join(Checkouts,App)) of
            true ->
                Ebin = join(Work,<<Base/binary,"/",App/binary,"/ebin">>),
                {ok,Fs} = file:list_dir(Ebin),
                lists:foldl(fun(F,A) -> collect_beam(App,unicode:characters_to_binary(F),Ebin,Deps,A) end,
                            Acc,lists:sort(Fs));
            false -> Acc
        end
    end,#pack{},lists:sort(Names)).

directories(_,[]) -> true;
directories(Root,[H|T]) ->
    P = join(Root,H),
    case file:read_link_info(P) of
        {ok,#file_info{type=directory}} -> directories(P,T);
        _ -> false
    end.

regular(File) ->
    case file:read_link_info(File) of
        {ok,#file_info{type=regular}} -> true;
        _ -> false
    end.

eligible(Source, Built) ->
    directories(Source,[<<"src">>]) andalso directories(Built,[<<"src">>]) andalso
    not lists:any(fun(F) -> filelib:is_file(join(Source,F)) end,
                  ["rebar.config.script","Makefile","c_src"]) andalso
    simple_config(join(Source,"rebar.config")) andalso
    lists:all(fun(D) -> same_inputs(Source,Built,D) end,[<<"src">>,<<"include">>]).

simple_config(File) ->
    case file:read_file(File) of
        {error,enoent} -> true;
        {ok,Bin} -> re:run(Bin,<<"hooks|parse_transform|port_specs|erl_first_files">>,
                           [{capture,none}]) =:= nomatch;
        _ -> false
    end.

same_inputs(Source,Built,D) ->
    case {file:read_link_info(join(Source,D)),file:read_link_info(join(Built,D))} of
        {{error,enoent},{error,enoent}} -> true;
        {{ok,#file_info{type=directory}},{ok,#file_info{type=directory}}} ->
            erm_work_deps:fingerprint(join(Source,D)) =:= erm_work_deps:fingerprint(join(Built,D));
        _ -> false
    end.

name(B) ->
    byte_size(B) =< 240 andalso
        re:run(B,<<"^[a-zA-Z0-9_][a-zA-Z0-9_@-]*\\z">>,[{capture,none}]) =:= match.

%% OTP's 'compressed' option wraps the entire on-disk BEAM in gzip.
%% Validate its envelope without loading code or decoding atoms. Keep the
%% original bytes so a restored file has the same digest as the clean build.
beam_format(<<16#1f,16#8b,8,_/binary>>=B) ->
    Z = zlib:open(),
    try
        %% Single gzip member, with no ignored trailing bytes.
        ok = zlib:inflateInit(Z,31,error),
        {Header,Size} = inflate_header(Z,B,<<>>,0),
        ok = zlib:inflateEnd(Z),
        beam_form(Header,Size,gzip)
    catch error:_ -> invalid
    after zlib:close(Z) end;
beam_format(B) -> beam_form(B,byte_size(B),raw).

beam_form(<<"FOR1",Size:32,"BEAM",_/binary>>,N,Format)
        when N > 12, Size+8 =:= N -> Format;
beam_form(_,_,_) -> invalid.

%% Count actual inflated bytes. The gzip trailer alone cannot enforce a bound.
inflate_header(Z,Data,Header,N) ->
    {Status,Chunk} = zlib:safeInflate(Z,Data),
    Total = N + iolist_size(Chunk),
    true = Total =< ?MAX_FILE,
    Prefix = case byte_size(Header) of
        12 -> Header;
        _ -> binary:part(iolist_to_binary([Header,Chunk]),0,min(12,Total))
    end,
    case Status of
        continue -> inflate_header(Z,[],Prefix,Total);
        finished -> {Prefix,Total}
    end.

collect_beam(App,F,Ebin,Deps,State) ->
    Mod = filename:rootname(F,<<".beam">>),
    case F =:= <<Mod/binary,".beam">> andalso name(Mod) andalso
         regular(join(Deps,<<App/binary,"/src/",Mod/binary,".erl">>)) of
        false -> State;
        true -> collect_file(App,Mod,join(Ebin,F),State)
    end.

collect_file(App,Mod,Path,#pack{count=N,bytes=Bytes,entries=Acc,gzip=Gzip}=State) ->
    case file:read_link_info(Path) of
        {ok,#file_info{type=regular,links=1,size=S}} when S =< ?MAX_FILE ->
            require(N < ?MAX_COUNT andalso Bytes + S + (N+1)*488 + 105 =< ?MAX_BYTES,
                    "Dependency pack too large"),
            case file:read_file(Path) of
                {ok,B} when byte_size(B) =:= S ->
                    case beam_format(B) of
                        invalid -> skip(App,Mod,<<"invalid or unsupported BEAM">>,State);
                        Format ->
                            Entry = [<<(byte_size(App)):16,(byte_size(Mod)):16,S:32>>,App,Mod,B],
                            Inc = case Format of gzip -> 1; raw -> 0 end,
                            State#pack{count=N+1,bytes=Bytes+S,entries=[Entry|Acc],gzip=Gzip+Inc}
                    end;
                _ -> skip(App,Mod,<<"unreadable or changed">>,State)
            end;
        _ -> skip(App,Mod,<<"missing, linked, irregular or oversized">>,State)
    end.

%% The verifier stages sources for every dependency. Rebar can build a
%% missing module itself. Report a bounded diagnostic even for a large tree.
skip(App,Mod,Why,#pack{skipped=N,first=First}=State) ->
    Detail = case N of
        0 -> <<App/binary,"/ebin/",Mod/binary,".beam (",Why/binary,")">>;
        _ -> First
    end,
    State#pack{skipped=N+1,first=Detail}.
