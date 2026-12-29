%%% Authenticated client for the existing ECAI conversation HTTP API.
%%% Run calls in a disposable UI worker: a call blocks until ECAI returns its
%%% complete JSON reply. The API has no token stream or server cancellation.
%%% No credentials, prompts, response bodies or transport exceptions are logged.
-module(erm_chat_api).

-export([config/1, list/1, create/2, get/2, send/3, update/3, delete/2,
         search/2, personalities/1, projects/1, login/3]).

-define(MAX_MESSAGE_BYTES, 16384).
-define(MAX_REQUEST_BYTES, 65536).

%% A missing token is valid configuration so the disconnected UI can open.
%% Callers may read an environment variable, but this module never persists it.
config(Opts) when is_map(Opts) ->
    try
        Url = utf8(maps:get(base_url, Opts, <<"http://127.0.0.1:9003">>)),
        true = byte_size(Url) > 0 andalso byte_size(Url) =< 4096,
        nomatch = re:run(Url, <<"[\\x00-\\x20\\x7f\\\\]">>),
        P = uri_string:parse(Url),
        Scheme = string:lowercase(maps:get(scheme, P)),
        Host0 = string:lowercase(maps:get(host, P)),
        true = is_binary(Host0) andalso byte_size(Host0) > 0,
        %% A loopback HTTP alias need not resolve DNS. HTTPS must retain its
        %% hostname so certificate verification and SNI keep the same identity.
        Host = case {Scheme, Host0} of
            {<<"http">>, <<"localhost">>} -> <<"127.0.0.1">>;
            _ -> Host0
        end,
        false = maps:is_key(userinfo, P),
        false = maps:is_key(query, P),
        false = maps:is_key(fragment, P),
        true = Scheme =:= <<"https">> orelse
               (Scheme =:= <<"http">> andalso loopback(Host)),
        Port = maps:get(port, P, case Scheme of <<"https">> -> 443; _ -> 80 end),
        true = is_integer(Port) andalso Port > 0 andalso Port =< 65535,
        Prefix = strip_slashes(maps:get(path, P, <<>>)),
        true = Prefix =:= <<>> orelse binary:first(Prefix) =:= $/,
        Token = utf8(maps:get(token, Opts, <<>>)),
        true = byte_size(Token) =< 16384,
        nomatch = re:run(Token, <<"[\\x00-\\x20\\x7f]">>),
        Timeout = bounded(timeout_ms, Opts, 120000, 100, 600000),
        %% Account compute can take 300 s including payment. Leave time for
        %% retrieval and saving, but honour an explicit overall deadline.
        ReplyTimeout = bounded(reply_timeout_ms, Opts, maps:get(timeout_ms, Opts, 330000), 100, 600000),
        ConnectTimeout = bounded(connect_timeout_ms, Opts, 5000, 100, 30000),
        Max = bounded(max_response_bytes, Opts, 8388608, 1024, 33554432),
        Limit = bounded(limit, Opts, 100, 1, 100),
        Indexes = indexes(maps:get(indexes, Opts, all)),
        Project = nullable(maps:get(project_id, Opts, undefined)),
        true = Project =:= undefined orelse byte_size(Project) =< 256,
        Base = uri_string:recompose(#{scheme => Scheme, host => Host,
                                     port => Port, path => Prefix}),
        {ok, #{base_url => Base, token => Token, host => Host, port => Port,
               scheme => Scheme, prefix => Prefix, timeout_ms => Timeout,
               reply_timeout_ms => ReplyTimeout,
               connect_timeout_ms => min(ConnectTimeout, Timeout),
               max_response_bytes => Max, limit => Limit,
               indexes => Indexes, project_id => Project}}
    catch _:_ -> fail(configuration, <<"Check the ECAI URL and connection settings. Use HTTPS, or HTTP on loopback.">>, false)
    end;
config(_) -> fail(configuration, <<"ECAI connection settings must be a map.">>, false).

list(Cfg) ->
    with_config(Cfg, fun(C) ->
        Q0 = [{<<"limit">>, integer_to_binary(maps:get(limit, C))}],
        Q = case maps:get(project_id, C) of
            undefined -> Q0;
            P -> Q0 ++ [{<<"project_id">>, P}]
        end,
        Path = <<"/ecai/conversations?", (query(Q))/binary>>,
        request(C, <<"GET">>, Path, undefined, conversations)
    end).

create(Cfg, Attributes) ->
    with_config(Cfg, fun(C) ->
        case attributes(Attributes, [<<"title">>, <<"project_id">>, <<"personality_ref">>]) of
            {ok, A0} ->
                A = case {maps:is_key(<<"project_id">>, A0), maps:get(project_id, C)} of
                    {false, P} when is_binary(P) -> A0#{<<"project_id">> => P};
                    _ -> A0
                end,
                request(C, <<"POST">>, <<"/ecai/conversations">>, A, conversation);
            E -> E
        end
    end).

get(Cfg, Id) -> conversation_request(Cfg, <<"GET">>, Id, undefined, conversation_messages).

send(Cfg, Id, Text0) ->
    with_config(Cfg, fun(C) ->
        try utf8(Text0) of
            Text when byte_size(Text) > ?MAX_MESSAGE_BYTES ->
                fail(message_too_large, <<"Messages must be at most 16,384 UTF-8 bytes.">>, false);
            Text ->
                case string:trim(Text) of
                    <<>> -> fail(invalid_message, <<"Write a message first.">>, false);
                    _ ->
                        Body0 = #{<<"message">> => Text},
                        {Body, Shape} = case maps:get(indexes, C) of
                            all -> {Body0, reply};
                            none -> {Body0#{<<"indexes">> => <<"none">>}, direct_reply};
                            Ids -> {Body0#{<<"indexes">> => Ids}, reply}
                        end,
                        with_id(Id, fun(Encoded, ValidId) ->
                            request(C, <<"POST">>, <<"/ecai/conversations/", Encoded/binary,
                                                      "/messages">>, Body, {Shape, ValidId})
                        end)
                end
        catch _:_ -> fail(invalid_message, <<"The message must contain valid UTF-8 text.">>, false)
        end
    end).

update(Cfg, Id, Attributes) ->
    case attributes(Attributes, [<<"title">>, <<"project_id">>, <<"personality_ref">>,
                                 <<"pinned">>, <<"archived">>]) of
        {ok, A} when map_size(A) > 0 ->
            conversation_request(Cfg, <<"PATCH">>, Id, A, conversation);
        {ok, _} -> fail(invalid_request, <<"Choose a conversation change first.">>, false);
        E -> E
    end.

delete(Cfg, Id) -> conversation_request(Cfg, <<"DELETE">>, Id, undefined, deleted).

search(Cfg, Query0) ->
    with_config(Cfg, fun(C) ->
        try utf8(Query0) of
            Query when byte_size(Query) > 0, byte_size(Query) =< 4096 ->
                B0 = #{<<"query">> => Query, <<"limit">> => maps:get(limit, C)},
                B = case maps:get(project_id, C) of
                    undefined -> B0;
                    P -> B0#{<<"project_id">> => P}
                end,
                request(C, <<"POST">>, <<"/ecai/conversations/search">>, B, results);
            _ -> fail(invalid_query, <<"Search text must contain 1 to 4,096 UTF-8 bytes.">>, false)
        catch _:_ -> fail(invalid_query, <<"Search text must contain valid UTF-8.">>, false)
        end
    end).

personalities(Cfg) ->
    with_config(Cfg, fun(C) ->
        request(C, <<"GET">>, <<"/ecai/conversations/personalities">>, undefined, items)
    end).

projects(Cfg) ->
    with_config(Cfg, fun(C) -> request(C, <<"GET">>, <<"/ecai/projects">>, undefined, projects) end).

%% Same-origin DamageBDD account authentication. The documented endpoint
%% returns an access_token; no bearer is sent with a password login.
%% Never keep a password in config, persistent storage, or a log.
login(Cfg, Username0, Password0) ->
    case config(Cfg) of
        {ok, C} ->
            try
                Username = utf8(Username0), Password = utf8(Password0),
                true = byte_size(Username) > 0 andalso byte_size(Username) =< 320,
                true = byte_size(Password) > 0 andalso byte_size(Password) =< 1024,
                true = binary:match(Username, <<0>>) =:= nomatch,
                true = binary:match(Password, <<0>>) =:= nomatch,
                request(C#{max_response_bytes => 16384}, <<"POST">>,
                        <<"/accounts/auth/">>,
                        #{<<"username">> => Username, <<"password">> => Password}, login)
            catch _:_ -> fail(invalid_credentials,
                             <<"Enter an email address and password to sign in.">>, false)
            end;
        E -> E
    end.

conversation_request(Cfg, Method, Id, Body, Shape) ->
    with_config(Cfg, fun(C) ->
        with_id(Id, fun(Encoded, ValidId) ->
            Expected = case Shape of deleted -> deleted; _ -> {Shape, ValidId} end,
            request(C, Method, <<"/ecai/conversations/", Encoded/binary>>, Body, Expected)
        end)
    end).

with_config(Cfg, Fun) ->
    case config(Cfg) of
        {ok, #{token := <<>>}} -> fail(auth_required, <<"Add your ECAI API bearer token to connect.">>, false);
        {ok, C} -> Fun(C);
        E -> E
    end.

with_id(Id0, Fun) ->
    try utf8(Id0) of
        Id when byte_size(Id) > 0, byte_size(Id) =< 256 -> Fun(quote(Id), Id);
        _ -> fail(invalid_id, <<"The conversation identifier is invalid.">>, false)
    catch _:_ -> fail(invalid_id, <<"The conversation identifier is invalid.">>, false)
    end.

%% Binary JSON keys remain binary throughout; no server data becomes an atom.
attributes(A, Allowed) when is_map(A) ->
    try
        B = maps:from_list([{attribute_key(K), attribute_value(K, V)} || {K, V} <- maps:to_list(A)]),
        true = map_size(B) =:= map_size(A),
        true = lists:all(fun(K) -> lists:member(K, Allowed) end, maps:keys(B)),
        {ok, B}
    catch _:_ -> fail(invalid_request, <<"The conversation settings are invalid.">>, false)
    end;
attributes(_, _) -> fail(invalid_request, <<"The conversation settings must be a map.">>, false).

attribute_key(title) -> <<"title">>;
attribute_key(project_id) -> <<"project_id">>;
attribute_key(personality_ref) -> <<"personality_ref">>;
attribute_key(pinned) -> <<"pinned">>;
attribute_key(archived) -> <<"archived">>;
attribute_key(K) when is_binary(K) -> K.

attribute_value(K0, V) ->
    case attribute_key(K0) of
        <<"pinned">> when is_boolean(V) -> V;
        <<"archived">> when is_boolean(V) -> V;
        <<"project_id">> when V =:= null; V =:= undefined -> null;
        K when K =:= <<"title">>; K =:= <<"project_id">>; K =:= <<"personality_ref">> -> utf8(V)
    end.

request(C, Method, Path, Body, Shape) ->
    Timeout = case Shape of
        {Kind, _} when Kind =:= reply; Kind =:= direct_reply -> maps:get(reply_timeout_ms, C);
        _ -> maps:get(timeout_ms, C)
    end,
    Deadline = erlang:monotonic_time(millisecond) + Timeout,
    case Shape of
        {direct_reply, _} ->
            %% Older servers may ignore the new scope. Require an affirmative
            %% capability before sending any prompt, using the same deadline.
            case request(C, <<"GET">>, <<"/ecai/chat">>, undefined, direct_support, Deadline) of
                {ok, _} -> request(C, Method, Path, Body, Shape, Deadline);
                Error -> Error
            end;
        _ -> request(C, Method, Path, Body, Shape, Deadline)
    end.

request(C, Method, Path, Body0, Shape, Deadline) ->
    Sensitive = process_flag(sensitive, true),
    %% Search is read-only despite POST. A failed modifying call may have reached
    %% the server; callers must reload history instead of automatically resending.
    Write = Method =/= <<"GET">> andalso Shape =/= results andalso Shape =/= login,
    try
        Body = case Body0 of undefined -> <<>>; _ -> jsx:encode(Body0) end,
        case byte_size(Body) =< ?MAX_REQUEST_BYTES of
            true ->
                {ok, _} = application:ensure_all_started(ssl),
                {ok, _} = application:ensure_all_started(gun),
                case remaining(Deadline) of
                    0 -> timeout(false);
                    _ -> perform(C, Method, Path, Body, Shape, Write, Deadline)
                end;
            false -> fail(request_too_large, <<"This request exceeds ECAI's 64 KiB limit.">>, false)
        end
    catch _:_ -> fail(client_unavailable, <<"The ECAI HTTP client could not complete this request.">>, Write)
    after process_flag(sensitive, Sensitive)
    end.

perform(C, Method, Path, Body, Shape, Write, Deadline) ->
    Options0 = #{protocols => [http], retry => 0,
                 %% Killing the disposable request worker must promptly close
                 %% its socket, rather than Gun's 15-second graceful default.
                 http_opts => #{closing_timeout => 100},
                 connect_timeout => maps:get(connect_timeout_ms, C)},
    Options = case maps:get(scheme, C) of
        <<"https">> ->
            Options0#{transport => tls, tls_opts => [
                {verify, verify_peer}, {cacerts, public_key:cacerts_get()},
                {server_name_indication, binary_to_list(maps:get(host, C))},
                {customize_hostname_check,
                 [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}]};
        <<"http">> -> Options0#{transport => tcp}
    end,
    case gun:open(binary_to_list(maps:get(host, C)), maps:get(port, C), Options) of
        {ok, Conn} ->
            Mon = erlang:monitor(process, Conn),
            try
                case gun:await_up(Conn, min(maps:get(connect_timeout_ms, C), remaining(Deadline))) of
                    {ok, http} ->
                        Token = maps:get(token, C),
                        AuthHeaders = case Shape of
                            login -> [];
                            direct_support -> [];
                            _ -> [{<<"authorization">>, <<"Bearer ", Token/binary>>}]
                        end,
                        Headers = AuthHeaders ++ [{<<"accept">>, <<"application/json">>},
                                   {<<"accept-encoding">>, <<"identity">>},
                                   {<<"content-type">>, <<"application/json">>},
                                   {<<"user-agent">>, <<"ERM-ECAI-Chat/1">>}],
                        Target = <<(maps:get(prefix, C))/binary, Path/binary>>,
                        Stream = gun:request(Conn, Method, Target, Headers, Body, #{flow => 1}),
                        response(Conn, Mon, Stream, C, Shape, Write, Deadline);
                    _ -> fail(connection, <<"Could not connect to ECAI. Check the URL and server.">>, false)
                end
            after
                gun:close(Conn),
                erlang:demonitor(Mon, [flush])
            end;
        _ -> fail(connection, <<"Could not open the ECAI connection.">>, false)
    end.

response(C, Mon, S, Config, Shape, Write, D) ->
    receive
        {gun_response, C, S, _Fin, Status, _Headers} when Status >= 300, Status < 400 ->
            fail(redirect, <<"ECAI redirected the request. Configure its final API URL.">>, Write, Status);
        {gun_response, C, S, Fin, Status, Headers} ->
            Max = maps:get(max_response_bytes, Config),
            case valid_headers(Headers, Max) of
                ok when Fin =:= fin -> decode(Status, <<>>, Shape, Write);
                ok -> body(C, Mon, S, Status, Max, Shape, Write, D, 0, []);
                {error, Kind, Message} -> fail(Kind, Message, Write, Status)
            end;
        {gun_inform, C, S, _, _} -> response(C, Mon, S, Config, Shape, Write, D);
        {gun_error, C, S, _} -> transport_failure(Write);
        {gun_error, C, _} -> transport_failure(Write);
        {gun_down, C, _, _, _} -> transport_failure(Write);
        {gun_down, C, _, _, _, _} -> transport_failure(Write);
        {'DOWN', Mon, process, C, _} -> transport_failure(Write)
    after remaining(D) -> timeout(Write)
    end.

body(C, Mon, S, Status, Max, Shape, Write, D, Count, Acc) ->
    receive
        {gun_data, C, S, Fin, Bytes} ->
            Next = Count + byte_size(Bytes),
            case Next =< Max of
                false -> fail(response_too_large, <<"ECAI's reply exceeds the configured size limit.">>, Write, Status);
                true when Fin =:= fin -> decode(Status, iolist_to_binary(lists:reverse([Bytes | Acc])), Shape, Write);
                true ->
                    gun:update_flow(C, S, 1),
                    body(C, Mon, S, Status, Max, Shape, Write, D, Next, [Bytes | Acc])
            end;
        {gun_trailers, C, S, _} -> decode(Status, iolist_to_binary(lists:reverse(Acc)), Shape, Write);
        {gun_error, C, S, _} -> transport_failure(Write);
        {gun_error, C, _} -> transport_failure(Write);
        {gun_down, C, _, _, _} -> transport_failure(Write);
        {gun_down, C, _, _, _, _} -> transport_failure(Write);
        {'DOWN', Mon, process, C, _} -> transport_failure(Write)
    after remaining(D) -> timeout(Write)
    end.

valid_headers(H, Max) ->
    Encoding = string:lowercase(proplists:get_value(<<"content-encoding">>, H, <<"identity">>)),
    case Encoding of
        <<"identity">> ->
            try proplists:get_value(<<"content-length">>, H) of
                undefined -> ok;
                L ->
                    N = binary_to_integer(L),
                    case N >= 0 andalso N =< Max of
                        true -> ok;
                        false -> {error, response_too_large, <<"ECAI's reply exceeds the configured size limit.">>}
                    end
            catch _:_ -> {error, invalid_response, <<"ECAI returned an invalid response length.">>}
            end;
        _ -> {error, invalid_response, <<"ECAI returned an unsupported compressed response.">>}
    end.

decode(Status, Bytes, Shape, Write) when Status >= 200, Status < 300 ->
    try jsx:decode(Bytes, [return_maps]) of
        #{<<"retrieval">> := #{<<"direct_chat">> := true}} = Data when Shape =:= direct_support ->
            {ok, Data};
        _ when Shape =:= direct_support ->
            fail(unsupported, <<"This server does not advertise Direct chat. Update the ECAI server to chat without indexes.">>, false, Status);
        #{<<"access_token">> := _} = Data when Shape =:= login ->
            case valid_shape(login, Data) of
                true -> {ok, #{<<"access_token">> => maps:get(<<"access_token">>, Data)}};
                false -> fail(invalid_response, <<"The server did not return a valid bearer token.">>, false, Status)
            end;
        #{<<"ok">> := true} = Data ->
            case valid_shape(Shape, Data) of
                true -> {ok, Data};
                false when element(1, Shape) =:= direct_reply ->
                    fail(invalid_response, <<"Could not verify the Direct reply. Check saved history and server support before resending.">>, Write, Status);
                false -> fail(invalid_response, <<"ECAI returned an incomplete conversation response.">>, Write, Status)
            end;
        _ -> fail(invalid_response, <<"ECAI returned an unexpected conversation response.">>, Write, Status)
    catch _:_ -> fail(invalid_response, <<"ECAI returned invalid JSON.">>, Write, Status)
    end;
decode(401, _Bytes, login, _Write) ->
    fail(unauthorized, <<"Incorrect credentials or an expired account. Try signing in again.">>, false, 401);
decode(Status, Bytes, {Shape, _}, _) when Shape =:= reply; Shape =:= direct_reply ->
    %% Server bodies and transport reasons can contain secrets or user input.
    %% Only recognize public error codes. Never display the body or details.
    Code = try jsx:decode(Bytes, [return_maps]) of
        #{<<"error">> := Value} -> Value;
        _ -> undefined
    catch _:_ -> undefined end,
    reply_error(Status, Shape, Code);
decode(Status, _Bytes, _Shape, Write) ->
    http_error(Status, Write andalso Status >= 500).

%% The conversation endpoint saves the user message before calling compute.
%% Refresh history even for a billing/conflict response. Never retry the POST.
reply_error(400, direct_reply, <<"invalid_index_selection">>) ->
    fail(rejected, <<"This server rejected Direct mode. Check that it supports chat without indexes.">>, false, 400);
reply_error(400, reply, <<"invalid_index_selection">>) ->
    fail(rejected, <<"Check your selected indexes or choose Direct to chat without indexes.">>, false, 400);
reply_error(401, _, <<"authenticated_account_required">>) ->
    http_error(401, true);
reply_error(413, _, <<"message_too_large">>) ->
    %% The server applies the same size limit to the generated assistant turn.
    fail(request_too_large, <<"The message or reply was too large to save. Check history before resending.">>, true, 413);
reply_error(503, reply, Code) when Code =:= <<"knowledge_unavailable">>;
                                  Code =:= <<"funded_indexes_unavailable">> ->
    fail(server, <<"Knowledge indexes are unavailable. Check history, then choose Direct to chat without indexes.">>, true, 503);
reply_error(502, _, Code) when Code =:= <<"compute_failed">>; Code =:= <<"account_provider_failed">> ->
    fail(server, <<"The model request failed. Check your provider, billing and history before resending.">>, true, 502);
reply_error(503, _, Code) when Code =:= <<"compute_unavailable">>; Code =:= <<"node_compute_unavailable">> ->
    fail(server, <<"Model compute is unavailable. Check your compute settings and saved history.">>, true, 503);
reply_error(Status, _, _) ->
    http_error(Status, Status >= 500 orelse Status =:= 402 orelse Status =:= 409).

http_error(Status, Uncertain) ->
    {Kind, Message} = case Status of
        400 -> {rejected, <<"ECAI rejected this message or conversation setting.">>};
        401 -> {unauthorized, <<"The ECAI token is missing, invalid, or expired.">>};
        402 -> {payment_required, <<"ECAI requires authenticated access or payment. Check your account.">>};
        403 -> {forbidden, <<"This account is not permitted to access the conversation or selected personality.">>};
        404 -> {not_found, <<"The conversation or ECAI API route was not found.">>};
        405 -> {unsupported, <<"This ECAI server does not support the requested operation.">>};
        409 -> {conflict, <<"ECAI reported a conflict. Refresh the conversation before continuing.">>};
        413 -> {request_too_large, <<"The message or request exceeds ECAI's size limit.">>};
        429 -> {rate_limited, <<"ECAI is rate limiting requests. Wait before trying again.">>};
        _ when Status >= 500 -> {server, <<"ECAI could not complete this request. Refresh history before resending.">>};
        _ -> {http, <<"ECAI returned an unsuccessful HTTP response.">>}
    end,
    fail(Kind, Message, Uncertain, Status).

valid_shape(login, #{<<"access_token">> := Token}) when is_binary(Token) ->
    byte_size(Token) >= 10 andalso byte_size(Token) =< 16384 andalso
    re:run(Token, <<"[\\x00-\\x20\\x7f]">>) =:= nomatch;
valid_shape({Shape, ExpectedId}, #{<<"conversation">> := #{<<"id">> := ExpectedId}} = P) ->
    valid_shape(Shape, P);
valid_shape({_, _}, _) -> false;
valid_shape(conversations, #{<<"conversations">> := L}) -> records(L, conversation);
valid_shape(conversation, #{<<"conversation">> := C}) -> record(C, conversation);
valid_shape(conversation_messages, #{<<"conversation">> := C, <<"messages">> := M}) ->
    record(C, conversation) andalso records(M, message)
        andalso conversation_messages(M, maps:get(<<"id">>, C), 0);
valid_shape(direct_reply, #{<<"selection">> := Selection,
                            <<"retrieval">> := #{<<"selection">> := Selection, <<"count">> := 0}} = P) ->
    direct_selection(Selection) andalso valid_shape(reply, P);
valid_shape(reply, #{<<"reply">> := Reply, <<"conversation">> := C,
                     <<"user_message">> := U} = P) ->
    text(Reply) andalso string:trim(Reply) =/= <<>>
        andalso record(C, conversation) andalso record(U, message)
        andalso maps:get(<<"role">>, U) =:= <<"user">>
        andalso maps:get(<<"conversation_id">>, U) =:= maps:get(<<"id">>, C)
        andalso valid_assistant(P, U, Reply);
valid_shape(results, #{<<"results">> := L}) -> records(L, search);
valid_shape(items, #{<<"items">> := L}) -> records(L, personality);
valid_shape(projects, #{<<"projects">> := L}) -> records(L, project);
valid_shape(deleted, _) -> true;
valid_shape(_, _) -> false.

%% The server may return a generated answer whose history append failed.
%% Only an explicit failure can omit the durable assistant message.
valid_assistant(#{<<"history_saved">> := false} = P, _, _) ->
    not maps:is_key(<<"assistant_message">>, P);
valid_assistant(#{<<"assistant_message">> := A} = P, U, Reply) ->
    maps:get(<<"history_saved">>, P, true) =:= true andalso record(A, message)
        andalso maps:get(<<"role">>, A) =:= <<"assistant">>
        andalso maps:get(<<"conversation_id">>, A) =:= maps:get(<<"conversation_id">>, U)
        %% Another client can append during generation. The paired messages
        %% in this response need not have consecutive sequence numbers.
        andalso maps:get(<<"seq">>, A) > maps:get(<<"seq">>, U)
        andalso maps:get(<<"content">>, A) =:= Reply;
valid_assistant(_, _, _) -> false.

direct_selection(#{<<"mode">> := <<"none">>} = Selection) ->
    maps:get(<<"indexes">>, Selection, []) =:= [];
direct_selection(_) -> false.

records(L, Type) when is_list(L) -> lists:all(fun(R) -> record(R, Type) end, L);
records(_, _) -> false.
record(#{<<"id">> := Id, <<"title">> := Title} = C, conversation) ->
    identifier(Id) andalso text(Title)
        andalso optional(C, <<"pinned">>, fun is_boolean/1)
        andalso optional(C, <<"archived">>, fun is_boolean/1)
        andalso optional(C, <<"personality_ref">>, fun identifier/1)
        andalso optional(C, <<"project_id">>, fun project_id/1)
        andalso optional(C, <<"message_count">>, fun nonnegative/1)
        andalso optional(C, <<"created_at">>, fun nonnegative/1)
        andalso optional(C, <<"updated_at">>, fun nonnegative/1);
record(#{<<"id">> := Id, <<"conversation_id">> := ConversationId,
         <<"seq">> := Seq, <<"role">> := Role, <<"content">> := Content}, message) ->
    identifier(Id) andalso identifier(ConversationId) andalso is_integer(Seq) andalso Seq > 0
        andalso (Role =:= <<"user">> orelse Role =:= <<"assistant">>) andalso text(Content);
record(#{<<"conversation_id">> := Id, <<"title">> := Title} = R, search) ->
    identifier(Id) andalso text(Title)
        andalso optional(R, <<"personality_ref">>, fun identifier/1)
        andalso optional(R, <<"project_id">>, fun project_id/1)
        andalso optional(R, <<"updated_at">>, fun nonnegative/1);
record(#{<<"ref">> := Ref, <<"name">> := Name}, personality) -> identifier(Ref) andalso text(Name);
record(#{<<"id">> := Id, <<"name">> := Name}, project) -> identifier(Id) andalso text(Name);
record(_, _) -> false.

%% The UI reconciles uncertain writes using durable sequence numbers. Accepting
%% a missing sequence as zero, duplicate sequences, or another conversation's
%% messages would corrupt that recovery logic, so reject the whole response.
conversation_messages([], _, _) -> true;
conversation_messages([M | Rest], Id, Previous) ->
    Seq = maps:get(<<"seq">>, M),
    maps:get(<<"conversation_id">>, M) =:= Id andalso Seq > Previous
        andalso conversation_messages(Rest, Id, Seq).
optional(Map, Key, Predicate) ->
    case maps:find(Key, Map) of error -> true; {ok, Value} -> Predicate(Value) end.
identifier(Value) -> text(Value) andalso byte_size(Value) > 0.
text(Value) when is_binary(Value) -> unicode:characters_to_binary(Value) =:= Value;
text(_) -> false.
project_id(null) -> true;
project_id(Value) -> identifier(Value).
nonnegative(N) -> is_integer(N) andalso N >= 0.

transport_failure(Write) -> fail(connection, <<"The ECAI connection closed before the response completed.">>, Write).
timeout(Write) -> fail(timeout, <<"ECAI did not reply before the timeout. Refresh history before resending.">>, Write).
fail(Kind, Message, Uncertain) -> {error, #{kind => Kind, message => Message, uncertain => Uncertain}}.
fail(Kind, Message, Uncertain, Status) ->
    {error, E} = fail(Kind, Message, Uncertain), {error, E#{status => Status}}.

bounded(Key, Opts, Default, Min, Max) ->
    N = maps:get(Key, Opts, Default), true = is_integer(N) andalso N >= Min andalso N =< Max, N.
utf8(B) when is_binary(B); is_list(B) ->
    Result = unicode:characters_to_binary(B), true = is_binary(Result), Result.
nullable(undefined) -> undefined;
nullable(null) -> undefined;
nullable(<<>>) -> undefined;
nullable(V) -> utf8(V).
indexes(all) -> all;
indexes(<<"all">>) -> all;
indexes(none) -> none;
indexes(<<"none">>) -> none;
indexes(L) when is_list(L), length(L) =< 128 ->
    true = lists:all(fun(I) -> is_binary(I) andalso byte_size(I) > 0 andalso byte_size(I) =< 128 end, L),
    lists:usort(L).
loopback(Host) ->
    case inet:parse_address(binary_to_list(Host)) of
        {ok, {127, _, _, _}} -> true;
        {ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true;
        _ -> false
    end.
strip_slashes(<<>>) -> <<>>;
strip_slashes(B) ->
    case binary:last(B) of $/ -> strip_slashes(binary:part(B, 0, byte_size(B) - 1)); _ -> B end.
quote(B) -> iolist_to_binary([quoted_byte(C) || <<C>> <= B]).
quoted_byte(C) when C >= $a, C =< $z; C >= $A, C =< $Z; C >= $0, C =< $9;
                    C =:= $-; C =:= $_; C =:= $.; C =:= $~ -> <<C>>;
quoted_byte(C) -> <<$%, (hex(C bsr 4)), (hex(C band 15))>>.
hex(N) when N < 10 -> $0 + N;
hex(N) -> $A + N - 10.
query(Pairs) -> iolist_to_binary(lists:join(<<"&">>, [[quote(K), <<"=">>, quote(V)] || {K,V} <- Pairs])).
remaining(D) -> max(0, D - erlang:monotonic_time(millisecond)).
