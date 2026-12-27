#!/usr/bin/env escript
%%! +S 2:2 -noinput -start_epmd false
%% Build a per-user Workbench executable with the installed development OTP.
%% No package-manager files, desktop services, Git refs or ledgers are changed.
-mode(compile).
-include_lib("kernel/include/file.hrl").
-define(MARK, <<"ERM native Workbench CLI v1">>).

main(Args) ->
    code:del_path("."),
    try run(Args)
    catch
        throw:{stop, Message} ->
            io:format(standard_error, "ERM installer: ~ts~n", [Message]), halt(1);
        error:{badmatch,{error, Reason}} when is_atom(Reason) ->
            io:format(standard_error, "ERM installer: ~ts~n", [file:format_error(Reason)]), halt(1);
        Class:Reason:Stack ->
            [{M,F,_,Where}|_] = Stack,
            io:format(standard_error, "ERM installer: ~p ~P in ~p:~p at line ~p~n",
                      [Class,Reason,5,M,F,proplists:get_value(line,Where,0)]), halt(1)
    end.

run(["install"]) -> install(false);
run(["install","--link"]) -> install(true);
run(["unlink"]) ->
    {Exe, Link} = paths(),
    case file:read_link(Link) of
        {ok, Exe} -> ok = file:delete(Link), io:format("Removed ~ts~n", [Link]);
        _ -> stop("No matching user link. Nothing removed.")
    end;
run(["bundle", File]) ->
    {ok, Self} = file:read_file(escript:script_name()),
    [Code|_] = binary:split(Self, marker()),
    Payload = [[marker(), Name, "\n%%|", binary:replace(Source, <<"\n">>, <<"\n%%|">>, [global])]
               || {Name,Source} <- sources()],
    ok = file:write_file(File, [Code, Payload, "\n"], [exclusive]),
    io:format("Created ~ts~n",[File]);
run(_) ->
    io:put_chars("Usage: escript erm-work-install.escript install [--link]\n"
                 "       escript erm-work-install.escript unlink\n"
                 "       escript erm-work-install.escript bundle OUTPUT\n"
                 "install builds ~/.local/lib/erm-work/bin/erm from Erlang sources.\n"
                 "--link also creates ~/.local/bin/erm if the name is unused.\n"
                 "unlink removes only that symlink. It never touches work items.\n").

stop(Message) -> throw({stop,Message}).

paths() ->
    Home = os:getenv("HOME",""),
    filename:pathtype(Home) =:= absolute orelse stop("Set HOME to your absolute home directory."),
    {filename:join(Home,".local/lib/erm-work/bin/erm"), filename:join(Home,".local/bin/erm")}.

private_dir(Path) ->
    {ok,#file_info{uid=Uid}} = file:read_file_info("/proc/self"),
    case file:read_link_info(Path) of
        {error,enoent} -> ok = file:make_dir(Path), ok = file:change_mode(Path,8#700);
        {ok,#file_info{type=directory,uid=Uid,mode=Mode}} when Mode band 8#022 =:= 0 -> ok;
        _ -> stop(["Expected a user-owned directory without external write access at ",Path])
    end.

install(LinkWanted) ->
    list_to_integer(erlang:system_info(otp_release)) >= 27 orelse stop("Use OTP 27 or later."),
    code:which(compile) =/= non_existing orelse stop("Install the OTP compiler first."),
    {Exe,Link} = paths(),
    Local = filename:dirname(filename:dirname(Link)),
    Lib = filename:join(Local,"lib"),
    Bin = filename:dirname(Exe),
    lists:foreach(fun private_dir/1,[Local,Lib,filename:dirname(Bin),Bin]),
    Tmp = filename:join(Bin,".build-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    ok = file:make_dir(Tmp),
    try
        ok = file:change_mode(Tmp,8#700),
        Files = sources(),
        {_,Launcher} = hd(Files),
        [<<"#!",Shebang/binary>>|_] = binary:split(Launcher,<<"\n">>),
        Beams = [build(Tmp,Name,Body) || {Name,Body} <- Files],
        Stage = filename:join(Tmp,"erm"),
        ok = escript:create(Stage, [{shebang,binary_to_list(Shebang)},
            {comment,binary_to_list(?MARK)},
            {emu_args,"+S 2:2 -noinput -start_epmd false -escript main erm_work_local"},
            {archive,Beams,[]}]),
        ok = file:change_mode(Stage,8#700),
        check(Stage,["work","--version"],<<"ERM Workbench (Erlang/OTP">>),
        check(Stage,["work","--help"],<<"deps [--fetch]">>),
        check(Stage,["work","--help"],<<"deps --warm">>),
        check(Stage,["work","--help"],<<"watch">>),
        check(Stage,["work","--help"],<<"worker start">>),
        check(Stage,["work","--help"],<<"pilot-add">>),
        check(Stage,["work","--help"],<<"codex ITEM">>),
        publish(Stage,Exe)
    after file:del_dir_r(Tmp) end,
    io:format("Installed ~ts~nVerified Workbench, semantic merge, download watcher and Codex bridge on OTP ~s.~n"
              "CLI only. Install the matching ERM desktop release. erm work watch observes the node worker.~n"
              "Offline verifier prepares checkout ebin directories before build hooks.~n"
              "Use codex login before the first Codex request. This installer does not start Codex.~n",
              [Exe,erlang:system_info(otp_release)]),
    case LinkWanted of true -> link_cli(Exe,Link); false -> ok end,
    io:format("Current PATH resolves erm to ~ts~nUse ~ts work --version to verify the exact executable.~n",
        [case os:find_executable("erm") of false -> "no executable"; P -> P end, Exe]).

publish(Stage,Exe) ->
    case file:read_link_info(Exe) of
        {error,enoent} -> ok = file:make_link(Stage,Exe);
        {ok,#file_info{type=regular}} ->
            {ok,F} = file:open(Exe,[read,raw,binary]),
            try
                {ok,Prefix} = file:read(F,512),
                binary:match(Prefix,?MARK) =/= nomatch orelse stop(["Refusing to replace ",Exe])
            after file:close(F) end,
            ok = file:rename(Stage,Exe);
        _ -> stop(["Refusing to replace ",Exe])
    end.

link_cli(Exe,Link) ->
    private_dir(filename:dirname(Link)),
    case file:make_symlink(Exe, Link) of
        ok -> io:format("Linked ~ts~n",[Link]);
        {error,eexist} ->
            case file:read_link(Link) of
                {ok,Exe} -> ok;
                _ -> io:format("Existing ~ts left untouched. Use ~ts directly.~n",[Link,Exe])
            end;
        {error,Reason} -> io:format("Link unavailable (~p). Use ~ts directly.~n",[Reason,Exe])
    end.

check(Stage,Args,Expected) ->
    P = open_port({spawn_executable,Stage},[binary,exit_status,stderr_to_stdout,{args,Args}]),
    receive_output(P,Expected,<<>>).

receive_output(P,Expected,Acc) ->
    receive
        {P,{data,B}} -> receive_output(P,Expected,<<Acc/binary,B/binary>>);
        {P,{exit_status,0}} ->
            binary:match(Acc,Expected) =/= nomatch orelse stop(["Unexpected CLI output: ",Acc]);
        {P,{exit_status,_}} -> stop(["CLI startup failed: ",Acc])
    after 30000 -> port_close(P), stop("CLI startup timed out.")
    end.

build(Tmp,Name,Source) ->
    Body = case Name of
        "erm_work_local" ->
            [_,Rest] = binary:split(Source,<<"\n">>),
            Rest;
        _ -> Source
    end,
    Path = filename:join(Tmp,Name ++ ".erl"),
    ok = file:write_file(Path,Body,[exclusive]),
    case compile:noenv_file(Path,[binary,deterministic,report,{d,'ERM_WORK_LOCAL'}]) of
        {ok,Mod,Beam} -> Name = atom_to_list(Mod), {Name ++ ".beam",Beam};
        _ -> stop(["Cannot compile ", Name])
    end.

names() ->
    ["erm_work_local","erm_work","erm_work_deps","erm_work_build_cache","erm_work_flow","erm_work_release","erm_work_git",
     "erm_work_inbox","erm_work_info","erm_work_legacy","erm_work_os","erm_work_store","erm_work_resolution",
     "erm_work_batch","erm_work_merge_memory","erm_work_recheck",
     "erm_work_trust","erm_work_verify","erm_work_eunit_guard","erm_work_pool","erm_work_semantic","erm_work_watch","erm_work_auto",
     "erm_work_worker","erm_work_service","erm_work_poller","erm_work_control","erm_work_sup",
     "erm_work_pilot","erm_work_pilot_worker","erm_work_pilot_merge","erm_work_pilot_codex",
     "erm_work_codex","erm_codex_models","erm_codex_port","erm_codex_session","erm_codex_store","erm_codex_sup",
     "ecai_index_job_codec","ecai_semantic_merge","ecai_merge_forms","ecai_merge_structured","ecai_merge_clauses"].

%% A distribution copy carries the same readable sources as comment blocks.
%% Only the unbundled script reads the source tree, relative to its own path.
marker() -> <<"\n%%!ERM-SOURCE ">>.

sources() ->
    {ok,Self} = file:read_file(escript:script_name()),
    case binary:split(Self,marker(),[global]) of
        [_] ->
            Dir = filename:dirname(filename:absname(escript:script_name())),
            App = filename:dirname(filename:dirname(Dir)),
            [{Name,load(case Name of
                "erm_work_local" -> filename:join(Dir,"erm");
                "ecai_" ++ _ -> filename:join([filename:dirname(App),"ecai","src",Name ++ ".erl"]);
                _ -> filename:join([App,"src",Name ++ ".erl"])
            end)} || Name <- names()];
        [_|Payload] ->
            length(Payload) =:= length(names()) orelse stop("Incomplete source bundle."),
            [begin
                [N,Text] = binary:split(B,<<"\n%%|">>),
                Name = binary_to_list(N),
                {Name,binary:replace(Text,<<"\n%%|">>,<<"\n">>,[global])}
            end || {Name,B} <- lists:zip(names(),Payload)]
    end.

load(Path) ->
    case file:read_file(Path) of
        {ok,Body} -> Body;
        _ -> stop(["Missing native source file ",Path])
    end.
