%% Optional authenticated music API. No GUI, MPV or desktop queue ownership.
-module(erm_subsonic).
-behaviour(gen_server).
-include_lib("kernel/include/file.hrl").
-export([child_spec/0, start/0, start_link/0, start_link/1, stop/0, sync/0,
         status/0, refresh/0, request/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2,
         code_change/3, format_status/1]).

child_spec() -> #{id => ?MODULE, start => {?MODULE, start_link, []}, restart => permanent,
                  shutdown => 10000, type => worker, modules => [?MODULE]}.

start() ->
    case whereis(?MODULE) of
        Pid when is_pid(Pid) -> {ok, Pid};
        undefined ->
            case {allowed_session(), whereis(erm_sup)} of
                {false, _} -> {error, not_a_user_session};
                {_, undefined} -> {error, erm_not_started};
                {true, _} ->
                    case supervisor:start_child(erm_sup, child_spec()) of
                        {error, already_present} -> supervisor:restart_child(erm_sup, ?MODULE);
                        {error, {already_started, P}} -> {ok, P};
                        R -> R
                    end
            end
    end.
start_link() -> start_link(application:get_env(erm, subsonic, #{})).
start_link(Opts) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

stop() ->
    case whereis(erm_sup) of
        undefined -> stop_direct();
        _ ->
            case lists:keymember(?MODULE, 1, supervisor:which_children(erm_sup)) of
                true ->
                    case supervisor:terminate_child(erm_sup, ?MODULE) of
                        ok -> supervisor:delete_child(erm_sup, ?MODULE);
                        E -> E
                    end;
                false -> stop_direct()
            end
    end.
stop_direct() -> case whereis(?MODULE) of undefined -> ok; P -> gen_server:stop(P) end.

sync() ->
    Config = application:get_env(erm, subsonic, #{}),
    case is_map(Config) andalso maps:get(enabled, Config, false) =:= true andalso allowed_session() of
        true -> start();
        false -> stop()
    end.

allowed_session() ->
    C = application:get_env(erm, display_manager, #{}),
    Mode = case C of M when is_map(M) -> maps:get(mode, M, disabled);
                    L when is_list(L) -> proplists:get_value(mode, L, disabled); _ -> disabled end,
    Mode =/= greeter andalso Mode =/= session_host.

status() -> case whereis(?MODULE) of
    undefined -> #{state => not_started}; _ -> call(status)
end.
refresh() -> call(refresh).

request(<<"getOpenSubsonicExtensions">>, _) ->
    {ok, #{<<"openSubsonicExtensions">> => [#{<<"name">> => <<"formPost">>, <<"versions">> => [1]}]}};
request(Action, Params) when is_binary(Action), is_list(Params), length(Params) =< 512 ->
    case call({authenticate, Params}) of
        ok ->
            case Action of
                <<"stream">> -> media(Action, Params);
                <<"download">> -> media(Action, Params);
                <<"getCoverArt">> -> media(Action, Params);
                _ -> call({api, Action, Params})
            end;
        Error -> Error
    end;
request(_, _) -> {error, 10, <<"Invalid request">>}.

call(M) ->
    try gen_server:call(?MODULE, M, 15000)
    catch exit:_ -> {error, 0, <<"ERM music service is unavailable">>} end.

init(Options) ->
    process_flag(trap_exit, true),
    case configuration(Options) of
        {ok, Config, Secret} ->
            case erm_subsonic_store:load(maps:get(state_file, Config), maps:get(username, Config)) of
                {ok, Data} ->
                    %% Clean up an orphan listener after an ungraceful service restart.
                    _ = erm_subsonic_http:stop_listener(),
                    case erm_subsonic_http:start_listener(Config) of
                        {ok, Listener} ->
                            Mon = erlang:monitor(process, Listener),
                            self() ! refresh,
                            {ok, #{config => Config, secret => Secret, data => Data,
                                   library => undefined, worker => undefined, timer => undefined,
                                   listener => Mon, streams => #{}, last_error => undefined,
                                   refreshed_at => undefined}};
                        {error, _} -> {stop, subsonic_listener_failed}
                    end;
                {error, Why} -> {stop, Why}
            end;
        {error, Why} -> {stop, Why}
    end.

configuration(O) when is_map(O) ->
    try
        User = unicode:characters_to_binary(maps:get(username, O)),
        true = is_binary(User) andalso byte_size(User) > 0 andalso byte_size(User) =< 128,
        SecretPath = filename:absname(unicode:characters_to_list(maps:get(password_file, O))),
        {ok, #file_info{type = regular, size = N, mode = Mode}} = file:read_link_info(SecretPath),
        true = N > 0 andalso N =< 4096 andalso Mode band 8#077 =:= 0,
        {ok, Raw} = file:read_file(SecretPath),
        Secret = trim_newline(Raw),
        true = byte_size(Secret) > 0,
        Port = maps:get(port, O, 8484), true = is_integer(Port) andalso Port >= 0 andalso Port =< 65535,
        Bind = maps:get(bind, O, {127, 0, 0, 1}), true = is_tuple(Bind),
        Streams = maps:get(max_streams, O, 8), true = is_integer(Streams) andalso Streams > 0 andalso Streams =< 64,
        Refresh = maps:get(refresh_ms, O, 60000), true = is_integer(Refresh) andalso Refresh >= 1000 andalso Refresh =< 3600000,
        StateDefault = filename:join(filename:basedir(user_data, "erm"), "subsonic/state.term"),
        StatePath = filename:absname(unicode:characters_to_list(maps:get(state_file, O, StateDefault))),
        true = StatePath =/= SecretPath,
        {ok, O#{username => User, password_file => SecretPath, state_file => StatePath,
                bind => Bind, port => Port, max_streams => Streams, refresh_ms => Refresh,
                library_module => maps:get(library_module, O, erm_subsonic_library),
                media_module => maps:get(media_module, O, erm_subsonic_media)}, Secret}
    catch _:_ -> {error, invalid_subsonic_configuration} end;
configuration(_) -> {error, invalid_subsonic_configuration}.

trim_newline(B) ->
    case byte_size(B) of
        0 -> B;
        N -> case binary:last(B) of
            10 -> trim_cr(binary:part(B, 0, N - 1));
            _ -> B
        end
    end.
trim_cr(<<>>) -> <<>>;
trim_cr(B) -> case binary:last(B) of 13 -> binary:part(B, 0, byte_size(B) - 1); _ -> B end.

handle_call(status, _, S) ->
    C = maps:get(config, S), L = maps:get(library, S),
    Port = try ranch:get_port(erm_subsonic_listener) catch _:_ -> maps:get(port, C) end,
    Reply = #{state => running, bind => maps:get(bind, C), port => Port,
              username => maps:get(username, C), loading => maps:get(worker, S) =/= undefined,
              tracks => case L of undefined -> 0; _ -> erm_subsonic_library:count(L) end,
              active_streams => map_size(maps:get(streams, S)),
              refreshed_at => maps:get(refreshed_at, S), last_error => maps:get(last_error, S)},
    {reply, Reply, S};
handle_call(refresh, _, S) -> {reply, ok, begin_refresh(S)};
handle_call({authenticate, P}, _, S) -> {reply, authenticate(P, S), S};
handle_call({api, <<"startScan">>, _}, _, S) ->
    S1 = begin_refresh(S),
    {reply, scan_status(S1), S1};
handle_call({api, <<"getScanStatus">>, _}, _, S) -> {reply, scan_status(S), S};
handle_call({api, Action, P}, _, S) ->
    {Reply, S1} = api(Action, P, S), {reply, Reply, S1};
handle_call({media_track, Id}, _, S) ->
    R = case maps:get(library, S) of
        undefined -> {error, 0, <<"Music library is loading">>};
        L -> erm_subsonic_library:lookup(Id, L)
    end,
    {reply, R, S};
handle_call(acquire_slot, {Pid, _}, S) ->
    C = maps:get(config, S), Slots = maps:get(streams, S),
    case map_size(Slots) < maps:get(max_streams, C) of
        true ->
            Mon = erlang:monitor(process, Pid),
            {reply, {ok, Mon, maps:get(media_module, C)}, S#{streams => Slots#{Mon => Pid}}};
        false -> {reply, {error, 0, <<"Too many simultaneous media requests">>}, S}
    end;
handle_call({release_slot, Mon}, {Pid, _}, S) ->
    Slots = maps:get(streams, S),
    case maps:find(Mon, Slots) of
        {ok, Pid} -> erlang:demonitor(Mon, [flush]),
                     {reply, ok, S#{streams => maps:remove(Mon, Slots)}};
        _ -> {reply, ok, S}
    end;
handle_call(_, _, S) -> {reply, {error, 0, <<"Unsupported request">>}, S}.

handle_cast(_, S) -> {noreply, S}.
handle_info(refresh, S) -> {noreply, begin_refresh(S#{timer => undefined})};
handle_info({library_ready, Ref, Result}, S = #{worker := {Pid, Mon, Ref}}) ->
    unlink(Pid), erlang:demonitor(Mon, [flush]),
    S1 = S#{worker => undefined},
    S2 = case Result of
        {ok, L} when is_map(L) ->
            Now = erlang:system_time(millisecond),
            Old = maps:get(library, S),
            Changed = Old =:= undefined orelse maps:get(revision, Old, undefined) =/= maps:get(revision, L, undefined),
            Stamp = case Changed of true -> Now; false -> maps:get(last_modified, Old, Now) end,
            S1#{library => L#{last_modified => Stamp}, refreshed_at => Now, last_error => undefined};
        _ -> S1#{last_error => library_refresh_failed}
    end,
    {noreply, schedule_refresh(S2)};
handle_info({'DOWN', Mon, process, _, _}, S = #{listener := Mon}) ->
    {stop, subsonic_listener_stopped, S};
handle_info({'DOWN', Mon, process, _, _}, S = #{worker := {_, Mon, _}}) ->
    {noreply, schedule_refresh(S#{worker => undefined, last_error => library_refresh_failed})};
handle_info({'DOWN', Mon, process, _, _}, S) ->
    {noreply, S#{streams => maps:remove(Mon, maps:get(streams, S))}};
handle_info(_, S) -> {noreply, S}.

begin_refresh(S = #{worker := W}) when W =/= undefined -> S;
begin_refresh(S) ->
    cancel(maps:get(timer, S)),
    Parent = self(), Ref = make_ref(), Mod = maps:get(library_module, maps:get(config, S)),
    {Pid, Mon} = spawn_opt(fun() ->
        Result = try Mod:load() catch _:_ -> {error, library_unavailable} end,
        Parent ! {library_ready, Ref, Result}
    end, [link, monitor]),
    S#{worker => {Pid, Mon, Ref}, timer => undefined}.
schedule_refresh(S) ->
    S#{timer => erlang:send_after(maps:get(refresh_ms, maps:get(config, S)), self(), refresh)}.
cancel(undefined) -> ok;
cancel(T) -> erlang:cancel_timer(T), ok.

scan_status(S) ->
    L = maps:get(library, S),
    {ok, #{<<"scanStatus">> => #{<<"scanning">> => maps:get(worker, S) =/= undefined,
       <<"count">> => case L of undefined -> 0; _ -> erm_subsonic_library:count(L) end}}}.

authenticate(P, S) ->
    try
        true = lists:all(fun({K, V}) -> is_binary(K) andalso is_binary(V); (_) -> false end, P),
        User = bounded(required(<<"u">>, P), 128),
        Version = bounded(required(<<"v">>, P), 32),
        _ = bounded(required(<<"c">>, P), 256),
        validate_version(Version),
        Plain = one(<<"p">>, P, undefined), Token = one(<<"t">>, P, undefined),
        Salt = one(<<"s">>, P, undefined), Key = one(<<"apiKey">>, P, undefined),
        case Key of undefined -> ok; _ -> fail(42, <<"API key authentication is not supported">>) end,
        Secret = maps:get(secret, S),
        Valid = case {Plain, Token, Salt} of
            {undefined, undefined, undefined} -> fail(10, <<"Authentication is required">>);
            {undefined, T, Salt0} when is_binary(T), is_binary(Salt0), byte_size(Salt0) > 0 ->
                _ = bounded(T, 32), _ = bounded(Salt0, 256),
                equal(T, binary:encode_hex(crypto:hash(md5, <<Secret/binary, Salt0/binary>>), lowercase));
            {P0, undefined, undefined} when is_binary(P0) -> equal(password(bounded(P0, 8192)), Secret);
            {undefined, _, _} -> fail(10, <<"Token and salt are both required">>);
            _ -> fail(43, <<"Conflicting authentication mechanisms">>)
        end,
        case equal(User, maps:get(username, maps:get(config, S))) andalso Valid of
            true -> ok;
            false -> fail(40, <<"Wrong username or password">>)
        end
    catch throw:{subsonic, C, M} -> {error, C, M}; _:_ -> {error, 40, <<"Wrong username or password">>} end.

password(<<"enc:", Hex/binary>>) ->
    try binary:decode_hex(Hex) catch _:_ -> fail(40, <<"Wrong username or password">>) end;
password(P) -> P.
equal(A, B) when is_binary(A), is_binary(B) ->
    %% Hashing before hash_equals also makes comparisons of different lengths safe.
    crypto:hash_equals(crypto:hash(sha256, A), crypto:hash(sha256, B)).
validate_version(B) ->
    try [binary_to_integer(X) || X <- binary:split(B, <<".">>, [global])] of
        [1, Minor, Patch] when Minor >= 0, Patch >= 0 ->
            case {Minor, Patch} =< {16, 1} of true -> ok; false -> fail(30, <<"Server protocol is 1.16.1">>) end;
        [Major, _, _] when Major > 1 -> fail(30, <<"Server protocol is 1.16.1">>);
        _ -> fail(10, <<"Invalid protocol version">>)
    catch error:_ -> fail(10, <<"Invalid protocol version">>) end.

api(<<"ping">>, _, S) -> {{ok, #{}}, S};
api(<<"getLicense">>, _, S) -> {{ok, #{<<"license">> => #{<<"valid">> => true}}}, S};
api(<<"getUser">>, P, S) ->
    try
        User = maps:get(username, maps:get(config, S)),
        case required(<<"username">>, P) =:= User of
            false -> fail(50, <<"User not authorized">>);
            true -> ok
        end,
        Roles = #{<<"username">> => User, <<"email">> => <<>>, <<"scrobblingEnabled">> => true,
          <<"adminRole">> => false, <<"settingsRole">> => false, <<"downloadRole">> => true,
          <<"uploadRole">> => false, <<"playlistRole">> => true, <<"coverArtRole">> => false,
          <<"commentRole">> => false, <<"podcastRole">> => false, <<"streamRole">> => true,
          <<"jukeboxRole">> => false, <<"shareRole">> => false, <<"videoConversionRole">> => false,
          <<"folder">> => [1], <<"maxBitRate">> => 0},
        {{ok, #{<<"user">> => Roles}}, S}
    catch throw:{subsonic, C, M} -> {{error, C, M}, S} end;
api(_, _, S = #{library := undefined}) -> {{error, 0, <<"Music library is loading; retry shortly">>}, S};
api(Action, P, S) ->
    L = maps:get(library, S), Data = maps:get(data, S), Cfg = maps:get(config, S),
    {Stored, NewData} = erm_subsonic_store:request(Action, P, L, Data, maps:get(username, Cfg)),
    Result = case Stored of
        unhandled -> case erm_subsonic_library:request(Action, P, L) of
            unhandled -> {error, 0, <<"Endpoint is not implemented by ERM">>};
            R -> R
        end;
        R -> R
    end,
    Commit = case erm_subsonic_store:persistent(Data) =:= erm_subsonic_store:persistent(NewData) of
        true -> ok;
        false -> erm_subsonic_store:save(maps:get(state_file, Cfg), NewData)
    end,
    case Commit of
        ok ->
            Decorated = case Result of {ok, Payload} -> {ok, erm_subsonic_store:decorate(Payload, NewData)}; _ -> Result end,
            {Decorated, S#{data => NewData}};
        _ -> {{error, 0, <<"Unable to save music preferences">>}, S}
    end.

media(Action, Params) ->
    try
        Id = required(<<"id">>, Params),
        case call({media_track, Id}) of
            {ok, Track} -> media_slot(Action, Params, Track);
            E -> E
        end
    catch throw:{subsonic, C, M} -> {error, C, M}; _:_ -> {error, 0, <<"Media request failed">>} end.

media_slot(Action, P, Track) ->
    case call(acquire_slot) of
        {ok, Ref, Mod} ->
            Result = try
                case Action of
                    <<"getCoverArt">> ->
                        case Mod:cover(Track) of
                            {ok, Jpeg} when is_binary(Jpeg), byte_size(Jpeg) =< 262144 -> {bytes, Jpeg, <<"image/jpeg">>};
                            _ -> {error, 70, <<"Cover art is unavailable">>}
                        end;
                    _ ->
                        %% This first implementation serves originals. Never silently
                        %% pretend a requested encoding or offset was produced.
                        case one(<<"timeOffset">>, P, <<"0">>) of <<"0">> -> ok; _ -> fail(0, <<"Time offset is not supported; use HTTP byte ranges">>) end,
                        resolved_media(Mod:resolve(Track), P)
                end
            catch throw:{subsonic, C, M} -> {error, C, M}; _:_ -> {error, 0, <<"Media request failed">>} end,
            case Result of
                {file, Path1, Mime1, Cleanup1} ->
                    {file, Path1, Mime1, fun() -> try Cleanup1() after call({release_slot, Ref}) end end};
                _ -> call({release_slot, Ref}), Result
            end;
        E -> E
    end.

one(K, P, Default) -> case [V || {Key, V} <- P, Key =:= K] of
    [] -> Default; [V] -> V; _ -> fail(10, <<"Duplicate scalar parameter">>) end.
required(K, P) -> case one(K, P, undefined) of
    undefined -> fail(10, <<"Missing parameter: ", K/binary>>);
    <<>> -> fail(10, <<"Empty parameter: ", K/binary>>);
    V -> V
end.
bounded(B, Max) when is_binary(B), byte_size(B) =< Max -> B;
bounded(_, _) -> fail(10, <<"Parameter is too long">>).
resolved_media({ok, Path, Mime}, P) -> resolved_media({ok, Path, Mime, fun() -> ok end}, P);
resolved_media({ok, Path, Mime, Cleanup}, P) ->
    try
        Original = string:lowercase(string:trim(filename:extension(unicode:characters_to_binary(Path)), leading, ".")),
        case one(<<"format">>, P, <<"raw">>) of
            <<"raw">> -> ok; <<>> -> ok; Original -> ok;
            _ -> fail(0, <<"Transcoding is not supported; select original format">>)
        end,
        {file, Path, Mime, Cleanup}
    catch Class:Reason:Stack -> Cleanup(), erlang:raise(Class, Reason, Stack) end;
resolved_media(_, _) -> {error, 70, <<"Recording is unavailable or still preparing; retry playback">>}.
fail(C, M) -> throw({subsonic, C, M}).

terminate(_, S) ->
    cancel(maps:get(timer, S, undefined)),
    case maps:get(worker, S, undefined) of
        {P, M, _} -> unlink(P), erlang:demonitor(M, [flush]), exit(P, shutdown);
        _ -> ok
    end,
    erm_subsonic_http:stop_listener(), ok.
code_change(_, S, _) -> {ok, S}.
format_status(Status) ->
    %% OTP crash/status reports must never print the API password or requests.
    Status#{state => redacted, message => redacted, log => []}.
