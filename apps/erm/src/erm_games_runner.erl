%% Local game execution. Every command is an executable plus argv: no shell.
%% Store clients hand off execution; only direct native/UMU/Wine processes
%% have an observable lifetime here. Authentication remains in each client.
-module(erm_games_runner).
-include_lib("kernel/include/file.hrl").
-export([normalize/1, plan/2, plan/3, start/3, expand/2, backend/1, valid_id/1]).

-define(MAX_TEXT, 8192).
-define(MAX_OUTPUT, 32768).

normalize(Input) when is_map(Input) ->
    try
        Allowed = [backend, executable, args, cwd, app_id, store, prefix,
                   proton, env, runner, flatpak_id, game_id],
        M0 = maps:from_list([{key(K, Allowed), V} || {K,V} <- maps:to_list(Input)]),
        B = backend(maps:get(backend, M0, native)),
        Args = arguments(maps:get(args, M0, [])),
        Env = environment(maps:get(env, M0, [])),
        Text = maps:fold(fun(K,V,A) ->
            case lists:member(K, [backend,args,env,store]) of
                true -> A;
                false -> case text(V) of [] -> A; S -> A#{K => S} end
            end
        end, #{backend => B, args => Args, env => Env}, M0),
        Store = store(maps:get(store, M0, legendary)),
        {ok, Text#{store => Store}}
    catch throw:R -> {error,R}; _:_ -> {error,invalid_launch_settings} end;
normalize(_) -> {error,invalid_launch_settings}.

plan(Input, Opts) -> plan(Input, Opts, normal).
plan(Input, Opts, Mode) when Mode =:= normal; Mode =:= ecai ->
    case normalize(Input) of
        {ok,M} ->
            try
                Plan = build(M, Opts),
                case Mode of
                    normal -> {ok,Plan};
                    ecai -> erm_games_ecai:wrap(M,Plan,Opts)
                end
            catch throw:R -> {error,R}; _:_ -> {error,invalid_launch_settings} end;
        E -> E
    end;
plan(_, _, _) -> {error,invalid_launch_mode}.

build(M = #{backend := B, args := Extra, env := Env0}, O) ->
    Home = maps:get(home, O, default_home()),
    {Command, Args, Tracking, DefaultCwd, AddedEnv} = case B of
        native ->
            Exe = executable(required(executable,M), Home),
            {Exe,Extra,direct,filename:dirname(Exe),[]};
        wine ->
            Exe = game_file(required(executable,M), Home),
            Prefix = prefix(M,O,Home),
            {runner(wine,M,Home),[Exe|Extra],direct,filename:dirname(Exe),[{"WINEPREFIX",Prefix}]};
        umu ->
            Exe = game_file(required(executable,M), Home),
            Prefix = prefix(M,O,Home),
            Proton = case maps:get(proton,M,"GE-Proton") of
                P = [$/|_] -> require_dir(P), P;
                [$~,$/|_] = P -> EP = expand(P,Home), require_dir(EP), EP;
                P -> P
            end,
            GameEnv = case maps:find(game_id,M) of {ok,G} -> [{"GAMEID",G}]; error -> [] end,
            {runner(umu,M,Home),[Exe|Extra],direct,filename:dirname(Exe),
             [{"WINEPREFIX",Prefix},{"PROTONPATH",Proton}|GameEnv]};
        steam ->
            Id = numeric_id(required(app_id,M)),
            {Cmd,PrefixArgs} = adapter(steam,M,Home),
            {Cmd,PrefixArgs ++ ["-silent","-applaunch",Id] ++ Extra,handoff,Home,[]};
        legendary ->
            Id = provider_id(required(app_id,M)),
            {runner(legendary,M,Home),["launch",Id] ++
                case Extra of [] -> []; _ -> ["--"|Extra] end,handoff,Home,[]};
        heroic ->
            no_extra_args(heroic,Extra), % Heroic owns per-game arguments and Wine setup.
            Id = provider_id(required(app_id,M)),
            Store = atom_to_list(maps:get(store,M)),
            URI = "heroic://launch?appName=" ++ uri(Id) ++ "&runner=" ++ Store,
            {Cmd,PrefixArgs} = adapter(heroic,M,Home),
            {Cmd,PrefixArgs ++ [URI],handoff,Home,[]};
        lutris ->
            no_extra_args(lutris,Extra),
            Id = numeric_id(required(app_id,M)),
            {Cmd,PrefixArgs} = adapter(lutris,M,Home),
            {Cmd,PrefixArgs ++ ["lutris:rungameid/" ++ Id],handoff,Home,[]}
    end,
    Cwd = expand(maps:get(cwd,M,DefaultCwd),Home),
    require_dir(Cwd),
    %% Managed prefix settings take priority over duplicate advanced env keys.
    Env = maps:to_list(maps:merge(maps:from_list(Env0),maps:from_list(AddedEnv))),
    #{backend=>B, executable=>Command, args=>Args, cwd=>Cwd, env=>Env,
      tracking=>Tracking, prefix=>proplists:get_value("WINEPREFIX",AddedEnv,undefined)}.

no_extra_args(_,[])->ok;
no_extra_args(B,_)->throw({configure_arguments_in_launcher,B}).

adapter(B,M,Home) ->
    case maps:find(flatpak_id,M) of
        {ok,Id} ->
            Expected = case B of steam -> "com.valvesoftware.Steam";
                heroic -> "com.heroicgameslauncher.hgl"; lutris -> "net.lutris.Lutris" end,
            case Id =:= Expected of true -> ok; false -> throw(invalid_flatpak_id) end,
            {executable(maps:get(runner,M,"flatpak"),Home),["run",Id]};
        error -> {runner(B,M,Home),[]}
    end.

runner(B,M,Home) ->
    Name = case B of umu -> "umu-run"; heroic -> "heroic"; _ -> atom_to_list(B) end,
    try executable(maps:get(runner,M,Name),Home)
    catch throw:{missing_executable,_} -> throw({missing_runner,B}) end.

prefix(M,O,Home) ->
    Id = maps:get(id,O,<<"custom">>),
    true = valid_id(Id),
    Root = maps:get(data_dir,O,filename:join([Home,".local","share","erm","games"])),
    expand(maps:get(prefix,M,filename:join([Root,"prefixes",binary_to_list(Id)])),Home).

required(K,M) -> case maps:get(K,M,[]) of [] -> throw({missing_setting,K}); V -> V end.
require_dir(Path) -> case filelib:is_dir(Path) of true -> ok; false -> throw({missing_directory,Path}) end.
game_file(P,Home) ->
    Path = expand(P,Home),
    case filelib:is_regular(Path) of true -> Path; false -> throw({missing_game_file,Path}) end.
executable(P,Home) ->
    Path = case lists:member($/,P) of
        true -> expand(P,Home);
        false -> case os:find_executable(P) of false -> throw({missing_executable,P}); E -> E end
    end,
    case file:read_file_info(Path) of
        {ok,#file_info{type=regular,mode=Mode}} when (Mode band 8#111) =/= 0 -> Path;
        _ -> throw({missing_executable,Path})
    end.

expand(P0,Home0) ->
    P = text(P0), Home = text(Home0),
    case P of "~" -> Home; [$~,$/|T] -> filename:join(Home,T);
        [] -> Home; _ -> filename:absname(P,Home) end.

numeric_id(Id) ->
    case length(Id) =< 20 andalso Id =/= [] andalso
        lists:all(fun(C) -> C >= $0 andalso C =< $9 end,Id) of
        true -> Id; false -> throw(invalid_app_id)
    end.
provider_id(Id) ->
    case length(Id) =< 256 andalso Id =/= [] andalso hd(Id) =/= $- andalso
        lists:all(fun(C) -> C >= 32 andalso C =/= 127 end,Id) of
        true -> Id; false -> throw(invalid_app_id)
    end.
uri(S) -> lists:flatten([case (C >= $a andalso C =< $z) orelse
        (C >= $A andalso C =< $Z) orelse (C >= $0 andalso C =< $9) orelse
        lists:member(C,"-_.~") of true -> [C]; false -> io_lib:format("%~2.16.0B",[C]) end
        || C <- binary_to_list(unicode:characters_to_binary(S))]).

backend(native) -> native; backend(wine) -> wine; backend(umu) -> umu;
backend(steam) -> steam; backend(heroic) -> heroic; backend(legendary) -> legendary;
backend(lutris) -> lutris;
backend(B) when is_binary(B) -> backend(binary_to_list(B));
backend("native") -> native; backend("wine") -> wine; backend("umu") -> umu;
backend("steam") -> steam; backend("heroic") -> heroic;
backend("legendary") -> legendary; backend("lutris") -> lutris;
backend(_) -> throw(invalid_backend).
store(legendary) -> legendary; store(gog) -> gog; store(nile) -> nile; store(sideload) -> sideload;
store(B) when is_binary(B) -> store(binary_to_list(B));
store("legendary") -> legendary; store("gog") -> gog; store("nile") -> nile;
store("sideload") -> sideload; store(_) -> throw(invalid_store).
key(K,Allowed) when is_atom(K) ->
    case lists:member(K,Allowed) of true -> K; false -> throw(unknown_launch_setting) end;
key(K,Allowed) when is_binary(K) ->
    case [A || A <- Allowed, atom_to_binary(A,utf8) =:= K] of
        [A] -> A; [] -> throw(unknown_launch_setting) end;
key(_,_) -> throw(unknown_launch_setting).
text(B) when is_binary(B),byte_size(B) =< ?MAX_TEXT ->
    case unicode:characters_to_list(B) of L when is_list(L) -> text(L); _ -> throw(invalid_text) end;
text(L) when is_list(L),length(L) =< ?MAX_TEXT ->
    case lists:all(fun(C) -> is_integer(C) andalso C>0 andalso C=<16#10ffff end,L) of
        true -> L; false -> throw(invalid_text) end;
text(_) -> throw(invalid_text).
arguments(A) when is_list(A),length(A)=<128 -> [text(X)||X<-A];
arguments(_) -> throw(invalid_arguments).
environment(E) when is_map(E) -> environment(maps:to_list(E));
environment(E) when is_list(E),length(E)=<64 ->
    [begin
        {K0,V0} = case Pair of {K1,V1} -> {K1,V1}; [K1,V1] -> {K1,V1} end,
        K=text(K0),V=text(V0),
        case re:run(K,"^[A-Za-z_][A-Za-z0-9_]{0,127}$",[{capture,none}]) of
            match -> {K,V}; _ -> throw(invalid_environment_key) end
     end || Pair<-E];
environment(_) -> throw(invalid_environment).
valid_id(B) when is_binary(B),byte_size(B)>0,byte_size(B)=<160 ->
    re:run(B,<<"^[A-Za-z0-9][A-Za-z0-9._:-]*$">>,[{capture,none}]) =:= match;
valid_id(_) -> false.
default_home() -> case os:getenv("HOME") of false -> "/tmp"; H -> H end.

%% The worker owns the port. UI closure never closes it. Output is bounded and
%% is returned only when the observed process exits; it is never a shell script.
start(Owner,Token,Plan) -> spawn_monitor(fun() -> run(Owner,Token,Plan) end).
run(Owner,Token,P) ->
    process_flag(trap_exit,true),
    Mon = erlang:monitor(process,Owner),
    try
        case maps:get(prefix,P,undefined) of
            undefined -> ok;
            Prefix -> ok = filelib:ensure_dir(filename:join(Prefix,".erm-prefix"))
        end,
        Port = open_port({spawn_executable,maps:get(executable,P)},
            [binary,exit_status,use_stdio,stderr_to_stdout,hide,
             {args,maps:get(args,P)},{cd,maps:get(cwd,P)},{env,maps:get(env,P)}]),
        Owner ! {game_started,Token,maps:get(tracking,P)},
        loop(Owner,Mon,Token,Port,<<>>)
    catch C:R -> Owner ! {game_failed,Token,{C,R}} end.
loop(Owner,Mon,Token,Port,Tail) ->
    receive
        {Port,{data,Bytes}} -> loop(Owner,Mon,Token,Port,tail(Tail,Bytes));
        {Port,{exit_status,Code}} -> Owner ! {game_exited,Token,Code,Tail};
        {'EXIT',Port,normal} -> loop(Owner,Mon,Token,Port,Tail);
        {'EXIT',Port,Reason} -> Owner ! {game_failed,Token,{port_exit,Reason}};
        {'DOWN',Mon,process,Owner,_} ->
            try port_close(Port) of
                true -> ok
            catch
                error:badarg -> ok
            end;
        _ -> loop(Owner,Mon,Token,Port,Tail)
    end.
tail(A,B) ->
    Joined = <<A/binary,B/binary>>,
    case byte_size(Joined) > ?MAX_OUTPUT of
        true -> binary:part(Joined,byte_size(Joined)-?MAX_OUTPUT,?MAX_OUTPUT);
        false -> Joined
    end.
