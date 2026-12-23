%% Resolve one conflicted index entry without loading downloaded code or
%% interning its atoms in the long-lived Workbench VM. No shell or Python.
-module(erm_work_semantic).
-export([resolve/4]).
-import(erm_work_os,[require/2]).
-define(MAX, 4 bsl 20).

resolve(Repo, Dir, Path, #{<<"1">> := {Mode, Base}, <<"2">> := {Mode, Main},
                          <<"3">> := {Mode, Incoming}} = Stages)
  when map_size(Stages) =:= 3, (Mode =:= <<"100644">> orelse Mode =:= <<"100755">>) ->
    Ext = filename:extension(Path),
    require(lists:member(Ext,[<<".erl">>,<<".md">>,<<".txt">>]),
            ["Cannot merge concurrent non-Erlang changes to ",Path]),
    Tmp = filename:join(Dir, erm_work_os:key()),
    ok = file:make_dir(Tmp),
    try
        Sources = [{"base",Base},{"current",Main},{"incoming",Incoming}],
        lists:foreach(fun({Name,Hash}) ->
            Size = binary_to_integer(erm_work_git:git(Repo,["cat-file","-s",Hash])),
            require(Size =< ?MAX, ["Cannot merge a source over 4 MiB: ",Path]),
            Data = erm_work_git:raw(Repo,["cat-file","blob",Hash]),
            require(byte_size(Data) =:= Size, "Git blob size changed"),
            ok = file:write_file(filename:join(Tmp,Name), Data, [exclusive])
        end, Sources),
        case Ext of
            <<".erl">> -> run(Tmp, Path);
            _ -> merge_text(Tmp,Path)
        end,
        Result = filename:join(Tmp,"result"),
        require(filelib:is_regular(Result) andalso filelib:file_size(Result) =< ?MAX,
                ["Cannot merge invalid or oversized result for ",Path]),
        {Mode, erm_work_git:git(Repo,["hash-object","-w","--no-filters","--",Result])}
    after file:del_dir_r(Tmp) end;
resolve(_, _, Path, _) ->
    require(false, ["Cannot merge addition, deletion, rename or mode conflict on ",Path]).

%% Only plain UTF-8 documentation; never invoke repository merge drivers.
merge_text(Tmp,Path) ->
    lists:foreach(fun(N) ->
        {ok,B} = file:read_file(filename:join(Tmp,N)),
        require(binary:match(B,<<0>>) =:= nomatch andalso
                is_binary(unicode:characters_to_binary(B)),
                ["Cannot merge non-text changes to ",Path])
    end,["base","current","incoming"]),
    {Code,Out} = erm_work_git:run(Tmp,["merge-file","-p","--","current","base","incoming"]),
    require(Code =:= 0, ["Cannot merge overlapping text changes to ",Path]),
    ok = file:write_file(filename:join(Tmp,"result"),Out,[exclusive]).

run(Tmp, Path) ->
    lists:foreach(fun(Module) -> beam(Tmp, Module) end,
                  [ecai_merge_forms,ecai_merge_clauses,ecai_merge_structured,ecai_semantic_merge]),
    Root = code:root_dir(),
    Bin = filename:join([Root,"erts-" ++ erlang:system_info(version),"bin"]),
    Runtime = filename:join(Bin,"erlexec"),
    Clean = [{K,false} || {K,_} <- os:env()],
    Env = maps:to_list(maps:from_list(Clean ++ [
        {"ROOTDIR",Root},{"BINDIR",Bin},{"EMU","beam"},{"PROGNAME","erl"},
        {"LANG","C.UTF-8"},{"PATH","/usr/bin:/bin"},{"HOME",Tmp},{"ERL_CRASH_DUMP","/dev/null"}])),
    Args = ["+S","2:2","+A","1","+t","131072","-noshell","-noinput","-no_dot_erlang",
            "-start_epmd","false","-mode","interactive"] ++ boot(Root)
           ++ ["-pa",Tmp,"-s","ecai_semantic_merge","cli"],
    {Code, Out} = erm_work_os:run(Runtime, Args, #{env=>Env,cwd=>Tmp,timeout=>30000,max=>1 bsl 20}),
    case Code of
        0 -> ok;
        1 -> require(false, ["Cannot merge ",Path,". ECAI review required. ",summary(Out)]);
        _ -> require(false, ["Cannot merge ",Path,". Isolated ECAI parser failed."])
    end.

%% Stage only the known Workbench distribution's four modules. Only literal
%% source bytes and these validated BEAMs are ever present in this directory.
beam(Tmp, Module) ->
    case code:get_object_code(Module) of
        {Module, Bytes, _File} ->
            {ok,{Module,Hash}} = beam_lib:md5(Bytes),
            require(code:is_loaded(Module) =:= false orelse Module:module_info(md5) =:= Hash,
                    "ECAI merge engine changed. Restart Workbench."),
            Dest = filename:join(Tmp, atom_to_list(Module) ++ ".beam"),
            ok = file:write_file(Dest,Bytes,[exclusive]);
        error -> require(false,"Missing ECAI merge engine. Reinstall Workbench.")
    end.

%% A bundled desktop release has a clean boot file of its own. A local
%% escript uses the standard OTP installation's no_dot_erlang boot.
boot(Root) ->
    Clean = filename:join([Root,"bin","no_dot_erlang"]),
    case filelib:is_regular(Clean ++ ".boot") of
        true -> ["-boot",Clean];
        false ->
            Data = filename:join([Root,"releases","start_erl.data"]),
            {ok,Bytes} = file:read_file(Data),
            [_,Vsn] = string:lexemes(binary_to_list(Bytes)," \r\n\t"),
            Boot = filename:join([Root,"releases",Vsn,"desktop_clean"]),
            require(filelib:is_regular(Boot ++ ".boot"),"Missing ERM desktop_clean boot"),
            Lib = filename:join(Root,"lib"),
            ["-boot",Boot,"-boot_var","ERTS_LIB_DIR",Lib,"-boot_var","SYSTEM_LIB_DIR",Lib]
    end.

summary(Data) ->
    First = hd(binary:split(Data,<<"\n">>)),
    Prefix = binary:part(First,0,min(byte_size(First),512)),
    case unicode:characters_to_binary(Prefix) of
        Text when is_binary(Text) ->
            re:replace(Text,<<"[\\x00-\\x1f\\x7f]">>,<<"?">>,[global,{return,binary}]);
        _ -> <<"Unsafe diagnostic omitted">>
    end.
