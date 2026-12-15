%% Shared local speech preferences. The user file contains only overrides;
%% all other settings continue to come from the normal application config.
-module(erm_voice_settings).
-include_lib("kernel/include/file.hrl").
-export([get/0, get/1, save/1, trigger_options/0,
         resolve_cli/1, resolve_stream/1, resolve_model/1]).
-compile({no_auto_import,[get/0,get/1]}).

get() -> get(#{}).
get(Input) ->
    result(fun() -> effective(trigger(), maps:merge(validate(Input), saved())) end).

trigger_options() ->
    result(fun() -> wake_options(trigger(), saved()) end).

%% Serialize saves across windows on this node. Stage and sync the preferences
%% before touching the live listener; the rename publishes a complete file.
save(Patch) ->
    %% Closing the GTK window can terminate its caller during a backend
    %% handover. Finish applying or rolling back the save independently.
    Caller = self(),
    Tag = make_ref(),
    {Pid, Monitor} = spawn_monitor(fun() ->
        Result = global:trans({?MODULE,self()}, fun() -> result(fun() -> save_patch(Patch) end) end, [node()]),
        Caller ! {Tag, Result}
    end),
    receive
        {Tag, Result} ->
            erlang:demonitor(Monitor, [flush]),
            case Result of aborted -> {error,settings_busy}; _ -> Result end;
        {'DOWN', Monitor, process, Pid, Reason} -> {error,{voice_settings_worker,Reason}}
    end.

save_patch(Patch0) ->
    Patch = validate(Patch0),
    Trigger = trigger(),
    Before = saved(),
    After = maps:merge(Before, Patch),
    Settings = effective(Trigger, After),
    OldOpts = wake_options(Trigger, Before),
    NewOpts = wake_options(Trigger, After),
    %% A CLI-only change is independent of the ambient microphone. An empty
    %% save retries a configured wake listener after installing its prerequisites.
    Apply = whereis(erm_sup) =/= undefined andalso
            (OldOpts =/= NewOpts orelse map_size(Patch) =:= 0),
    case Before =:= After of
        true -> apply_runtime(Apply, OldOpts, NewOpts);
        false ->
            Path = settings_path(),
            Temp = Path ++ "." ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12))),
            check_io(filelib:ensure_dir(Path)),
            {ok, Handle} = opened(file:open(Temp,[write,binary,raw,exclusive])),
            try
                try
                    check_io(file:change_mode(Temp,8#600)),
                    check_io(file:write(Handle, unicode:characters_to_binary(io_lib:format("~tp.~n",[After])))),
                    check_io(file:sync(Handle))
                after check_io(file:close(Handle)) end,
                apply_runtime(Apply, OldOpts, NewOpts),
                case file:rename(Temp, Path) of
                    ok -> ok;
                    {error, Why} ->
                        case runtime(Apply, NewOpts, OldOpts) of
                            ok -> fail({voice_preferences, Why});
                            {error, Revert} -> fail({voice_preferences, Why, {restore_failed,Revert}})
                        end
                end
            after file:delete(Temp) end
    end,
    Settings.

apply_runtime(Apply, Old, New) ->
    case runtime(Apply, Old, New) of
        ok -> ok;
        {error,Reason} -> fail(Reason)
    end.
runtime(false, _, _) -> ok;
runtime(true, Old, New) ->
    try erm_sup:apply_voice_settings(Old, New)
    catch Class:Reason -> {error,{voice_runtime,Class,Reason}} end.

settings_path() -> filename:join(filename:basedir(user_config,"erm"),"voice.config").

saved() ->
    Path = settings_path(),
    case file:read_file_info(Path) of
        {error,enoent} -> #{};
        {ok,#file_info{type=regular,size=Size}} when Size =< 65536 ->
            case file:consult(Path) of
                {ok,[Opts]} when is_map(Opts) -> validate(Opts);
                {error,Why} -> fail({voice_preferences,Why});
                _ -> fail(invalid_voice_preferences)
            end;
        {ok,_} -> fail(invalid_voice_preferences);
        {error,Why} -> fail({voice_preferences,Why})
    end.

trigger() -> options(application:get_env(erm,whisper_trigger,[])).
options(M) when is_map(M) -> M;
options(L) when is_list(L) ->
    case lists:all(fun(K) when is_atom(K) -> true;
                      ({K,_}) when is_atom(K) -> true;
                      (_) -> false end, L) of
        true -> proplists:to_map(L);
        false -> fail(invalid_voice_configuration)
    end;
options(_) -> fail(invalid_voice_configuration).

effective(Trigger, Overrides) ->
    {Files, _WakeModel} = legacy_paths(Trigger),
    maps:merge(maps:merge(Files, Overrides), common(Trigger,Overrides)).

legacy_paths(Trigger) ->
    Native = options(maps:get(native,Trigger,#{})),
    Notes = options(application:get_env(erm,voice_notes,#{})),
    DJ = options(application:get_env(erm,dj_session,#{})),
    Voice = options(maps:get(voice,DJ,#{})),
    TalkModels = [{Voice,whisper_model},{DJ,whisper_model},{Notes,whisper_model}],
    WakeModels = [{Trigger,model},{Native,whisper_model}],
    Files = #{whisper_cli => first_path([{Voice,whisper_cli},{DJ,whisper_cli},{Notes,whisper_cli}]),
              whisper_stream => first_path([{Trigger,bin}]),
              whisper_model => first_path(TalkModels ++ WakeModels)},
    {Files, first_path(WakeModels ++ TalkModels)}.

%% Legacy DJ and streaming installations may have deliberately distinct models.
%% Leave them independent unless the user has saved a shared override.
wake_options(Trigger, Overrides) ->
    Common0 = common(Trigger, Overrides),
    %% The phrase recognizer stores its trained wake template in the profile.
    %% Supply a valid seed for a new profile while retaining Whisper's aliases
    %% so switching back restores the original list.
    Common = case {maps:get(backend, Common0), maps:get(trigger_phrases, Common0)} of
        {phrases, [_,_|_]} -> Common0#{trigger_phrases=>[<<"bob">>]};
        _ -> Common0
    end,
    Native = options(maps:get(native,Trigger,#{})),
    {Legacy, WakeModel} = legacy_paths(Trigger),
    Files = maps:merge(Legacy, Overrides),
    Model = maps:get(whisper_model, Overrides, WakeModel),
    %% Use the CLI's matching installed stream binary when it is the only
    %% configured tool. A CLI-only edit without a sibling must not restart or
    %% demand a missing ambient worker.
    Bin = case {maps:get(backend,Common), maps:get(whisper_stream, Files)} of
        {whisper_cpp, auto} ->
            Neighbours = sibling_paths(maps:get(whisper_cli,Files), ["whisper-stream","stream"]),
            case lists:search(fun executable_file/1, Neighbours) of
                {value, Path} -> Path;
                false -> auto
            end;
        {_, Stream} -> Stream
    end,
    Opts = (maps:merge(Trigger, Common))#{bin=>Bin, model=>Model},
    case {maps:get(backend, Common), maps:find(whisper_model,Overrides)} of
        {native, {ok, auto}} -> Opts#{native=>maps:remove(whisper_model,Native)};
        {native, {ok, P}} -> Opts#{native=>Native#{whisper_model=>full(P)}};
        _ -> Opts
    end.

common(Trigger, Overrides) ->
    B = backend(maps:get(backend, Overrides, maps:get(backend,Trigger,whisper_cpp))),
    Host = case inet:gethostname() of {ok,H} -> H; _ -> "unknown-host" end,
    Default = case B of whisper_cpp -> maps:get(hostname,Trigger,Host); _ -> "bob" end,
    Wake = phrases(maps:get(trigger_phrases,Overrides,maps:get(trigger_phrases,Trigger,[Default]))),
    #{backend=>B, enabled=>boolean(maps:get(enabled,Overrides,maps:get(enabled,Trigger,true))),
      trigger_phrases=>Wake}.

first_path([]) -> auto;
first_path([{Map,Key}|Rest]) ->
    case maps:get(Key, Map, undefined) of
        undefined -> first_path(Rest);
        auto -> auto;
        <<>> -> first_path(Rest);
        [] -> first_path(Rest);
        Value -> preference_path(Value)
    end.

validate(M) when is_map(M) ->
    maps:map(fun(backend, B) -> backend(B);
                (enabled,E) -> boolean(E);
                (trigger_phrases,P) -> phrases(P);
                (K,V) when K =:= whisper_cli; K =:= whisper_stream; K =:= whisper_model ->
                     preference_path(V);
                (K,_) -> fail({unknown_voice_setting,K}) end, M);
validate(_) -> fail(invalid_voice_configuration).

backend(whisper) -> whisper_cpp;
backend(B) when B =:= whisper_cpp; B =:= native; B =:= phrases -> B;
backend(V) -> fail({invalid_voice_backend,V}).
boolean(true) -> true;
boolean(false) -> false;
boolean(_) -> fail(invalid_wake_enabled).

phrases(P) when is_binary(P) -> phrases([P]);
phrases([C|_] = P) when is_integer(C) -> phrases([unicode:characters_to_binary(P)]);
phrases(P) when is_list(P), P =/= [], length(P) =< 32 ->
    lists:map(fun(V) ->
        B = string:trim(unicode:characters_to_binary(V)),
        case is_binary(B) andalso byte_size(B) > 0 andalso byte_size(B) =< 256 andalso
             re:run(B,"[\\p{L}\\p{N}]",[unicode,{capture,none}]) =:= match of
            true -> B;
            false -> fail(invalid_wake_phrase)
        end
    end, P);
phrases(_) -> fail(invalid_wake_phrase).

preference_path(auto) -> auto;
preference_path(V) when is_binary(V); is_list(V) ->
    case string:trim(unicode:characters_to_list(V)) of
        [] -> auto;
        P when is_list(P), length(P) =< 4096 ->
            case lists:member(0,P) of true -> fail(invalid_voice_path); false -> P end;
        _ -> fail(invalid_voice_path)
    end;
preference_path(_) -> fail(invalid_voice_path).

resolve_cli(Options) ->
    %% A locally built whisper-stream and whisper-cli normally share a bin dir.
    executable(whisper_cli, Options, "whisper-cli", "main", whisper_stream).
resolve_stream(Options) ->
    executable(whisper_stream, Options, "whisper-stream", "stream", whisper_cli).

executable(Key, Map, Name, OldName, Sibling) ->
    result(fun() ->
        Value = preference_path(maps:get(Key,Map,auto)),
        Paths = case Value of
            auto ->
                Side = sibling_paths(maps:get(Sibling, Map, auto), [Name, OldName]),
                Side ++ [os:find_executable(Name)] ++
                    [filename:join(D,Name) || D <- ["/usr/bin","/usr/local/bin","/opt/whisper.cpp/build/bin"]] ++
                    [filename:join("/opt/whisper.cpp", OldName)];
            _ -> [executable_path(Value)]
        end,
        Error = case Key of whisper_cli -> whisper_cli_not_found; whisper_stream -> whisper_stream_not_found end,
        find_path(Paths, fun executable_file/1, {Error, Value})
    end).

sibling_paths(Other, Names) ->
    case executable_path(preference_path(Other)) of
        false -> [];
        Full -> [filename:join(filename:dirname(Full), Name) || Name <- Names]
    end.

executable_path(auto) -> false;
executable_path(P) ->
    case lists:member($/,P) of true -> full(P); false -> os:find_executable(P) end.

executable_file(P) ->
    case file:read_file_info(P) of
        {ok,#file_info{type=regular,mode=Mode}} -> Mode band 8#111 =/= 0;
        _ -> false
    end.

resolve_model(Options) ->
    result(fun() ->
        Value = preference_path(maps:get(whisper_model, Options, auto)),
        Paths = case Value of auto -> model_candidates(); _ -> [full(Value)] end,
        find_path(Paths, fun readable_model/1, {whisper_model_not_found,Value})
    end).

readable_model(P) ->
    case file:read_file_info(P) of
        {ok,#file_info{type=regular,access=Access}} -> Access =:= read orelse Access =:= read_write;
        _ -> false
    end.

model_candidates() ->
    Data = filename:basedir(user_data,"whisper.cpp"),
    Dirs = [filename:join(Data,"models"), filename:join(filename:basedir(user_data,"whisper-toggle"),"models"),
            filename:basedir(user_cache,"whisper"), "/usr/share/whisper.cpp/models",
            "/usr/local/share/whisper.cpp/models", "/opt/whisper.cpp/models"],
    Names = ["ggml-large-v3-turbo.bin","ggml-large-v3.bin","ggml-medium.en.bin","ggml-medium.bin",
             "ggml-small.en.bin","ggml-small.bin","ggml-base.en.bin","ggml-base.bin",
             "ggml-tiny.en.bin","ggml-tiny.bin"],
    Common = [filename:join(D,N) || N <- Names, D <- Dirs],
    %% Accept quantised variants of speech models too. VAD models may reside
    %% in the same directory; only Whisper model families are eligible.
    More = [P || D <- Dirs, P <- filelib:wildcard(filename:join(D,"ggml-*.bin")),
                 re:run(filename:basename(P),"^ggml-(tiny|base|small|medium|large)([.-]|$)",
                        [{capture,none}]) =:= match],
    Common ++ More ++ cached_models().

cached_models() ->
    try
        Native = options(maps:get(native,trigger(),#{})),
        Id = maps:get(model_id,Native,native_voice_base_en),
        case erm_model_pull:installed_path(Id,whisper_model) of
            {ok,P} -> [P];
            _ -> []
        end
    catch error:undef -> [] end.

find_path([], _, Error) -> fail(Error);
find_path([false|Rest], Pred, Error) -> find_path(Rest,Pred,Error);
find_path([P|Rest], Pred, Error) ->
    case Pred(P) of true -> filename:absname(P); false -> find_path(Rest,Pred,Error) end.

full("~/" ++ S) -> filename:join(os:getenv("HOME"),S);
full(P) -> filename:absname(P).

result(Fun) ->
    try {ok,Fun()}
    catch throw:{setting_error,Reason} -> {error,Reason};
          error:_ -> {error,invalid_voice_configuration} end.
opened({ok,H}) -> {ok,H};
opened({error,Why}) -> fail({voice_preferences,Why}).
check_io(ok) -> ok;
check_io({error,Why}) -> fail({voice_preferences,Why}).
fail(Reason) -> throw({setting_error,Reason}).
