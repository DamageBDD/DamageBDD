%% SPDX-License-Identifier: Apache-2.0
%% Native Google Gemini generateContent + embedContent adapter for damage_ai.
%% Uses damage_gun for connections/TLS/proxy policy; reads bounded chunks itself.
-module(damage_ai_gemini).
-behaviour(damage_ai_backend).
-export([invoke/2, endpoint/1, payload/2, decode/3]).
-import(damage_ai, [require/2, text/1]).

-define(DEFAULT_BASE_URL, <<"https://generativelanguage.googleapis.com/v1beta">>).

-spec invoke(list(), map()) -> {ok, map()} | {error, term()}.
invoke(P, Request) ->
    damage_ai:safe(fun() ->
        Deadline = erlang:monotonic_time(millisecond) +
                   proplists:get_value(timeout_ms, P, 30000),
        E = endpoint(P),
        {Suffix, Model, Payload} = payload(P, Request),
        Encoded = jsx:encode(Payload),
        Headers = [{<<"content-type">>, <<"application/json">>},
                   {<<"accept">>, <<"application/json">>},
                   {<<"accept-encoding">>, <<"identity">>} | auth_headers(P)],
        Response = request(E, Suffix, Headers, Encoded, P, Deadline),
        decode(maps:get(operation, Request), Model, damage_ai:json(Response))
    end).

%% Profiles are operator-owned; features cannot supply or override this URL.
-spec endpoint(list()) -> map().
endpoint(P) ->
    Url = text(proplists:get_value(base_url, P, ?DEFAULT_BASE_URL)),
    require(byte_size(Url) > 0 andalso byte_size(Url) =< 2048, invalid_endpoint),
    Parsed = uri_string:parse(Url),
    require(is_map(Parsed), invalid_endpoint),
    require(not lists:any(fun(K) -> maps:is_key(K, Parsed) end,
                          [userinfo, query, fragment]), invalid_endpoint),
    Scheme = maps:get(scheme, Parsed, undefined),
    Host = maps:get(host, Parsed, <<>>),
    require(is_binary(Host) andalso byte_size(Host) > 0, invalid_endpoint),
    {Transport, DefaultPort} = case Scheme of
        <<"https">> -> {tls, 443};
        <<"http">> ->
            require(proplists:get_value(allow_loopback_http, P, false) =:= true
                    andalso lists:member(Host, [<<"127.0.0.1">>, <<"::1">>]),
                    insecure_endpoint),
            {tcp, 80};
        _ -> throw({ai_error, invalid_endpoint})
    end,
    Port = maps:get(port, Parsed, DefaultPort),
    require(is_integer(Port) andalso Port > 0 andalso Port =< 65535, invalid_endpoint),
    Path = string:trim(maps:get(path, Parsed, <<>>), trailing, "/"),
    #{host => binary_to_list(Host), port => Port, path => Path, transport => Transport}.

-spec payload(list(), map()) -> {binary(), binary(), map()}.
payload(P, #{operation := embedding, input := Input}) ->
    Model = normalize_model_id(configured_model(embedding_model, P)),
    FullModel = <<"models/", Model/binary>>,
    Body = #{<<"model">> => FullModel,
             <<"content">> => #{<<"parts">> => [#{<<"text">> => text(Input)}]}},
    {<<"/", FullModel/binary, ":embedContent">>, Model, Body};
payload(P, #{operation := chat, messages := Messages, json := Json} = Request) ->
    Model = normalize_model_id(configured_model(model, P)),
    {Contents, SystemParts} = split_messages(Messages),
    require(Contents =/= [], missing_input),
    Gen0 = #{<<"maxOutputTokens">> => proplists:get_value(max_output_tokens, P, 1024)},
    Gen1 = case proplists:get_value(temperature, P, undefined) of
        undefined -> Gen0;
        T when is_number(T), T >= 0, T =< 2 -> Gen0#{<<"temperature">> => T};
        _ -> throw({ai_error, invalid_profile})
    end,
    Gen2 = apply_json_config(proplists:get_value(json_mode, P, json_object),
                             Json, maps:get(schema, Request, undefined), Gen1),
    Body0 = #{<<"contents">> => Contents, <<"generationConfig">> => Gen2},
    Body1 = case SystemParts of
        [] -> Body0;
        _ ->
            SysText = iolist_to_binary(lists:join(<<"\n\n">>, SystemParts)),
            Body0#{<<"systemInstruction">> => #{<<"parts">> => [#{<<"text">> => SysText}]}}
    end,
    {<<"/models/", Model/binary, ":generateContent">>, Model, Body1}.

configured_model(Key, P) ->
    Model = text(proplists:get_value(Key, P, <<>>)),
    require(byte_size(Model) > 0 andalso byte_size(Model) =< 256, missing_model),
    require(binary:match(Model, [<<"..">>, <<"?">>, <<"#">>, <<"\\">>, <<"\r">>, <<"\n">>, <<0>>]) =:= nomatch,
            invalid_profile),
    Model.

normalize_model_id(<<"models/", Rest/binary>>) ->
    require(byte_size(Rest) > 0 andalso binary:match(Rest, <<"/">>) =:= nomatch, invalid_profile),
    Rest;
normalize_model_id(Model) ->
    require(binary:match(Model, <<"/">>) =:= nomatch, invalid_profile),
    Model.

split_messages(Messages) when is_list(Messages) ->
    {Turns, Systems} = lists:foldl(fun(M, {AccTurns, AccSys}) ->
        require(is_map(M), invalid_input),
        Role = text(maps:get(<<"role">>, M, maps:get(role, M, <<"user">>))),
        Content = text(maps:get(<<"content">>, M, maps:get(content, M, <<>>))),
        case Role of
            R when R =:= <<"system">>; R =:= <<"developer">> ->
                case Content of
                    <<>> -> {AccTurns, AccSys};
                    _ -> {AccTurns, [Content | AccSys]}
                end;
            R when R =:= <<"assistant">>; R =:= <<"model">> ->
                {[#{<<"role">> => <<"model">>, <<"parts">> => [#{<<"text">> => Content}]} | AccTurns], AccSys};
            <<"user">> ->
                {[#{<<"role">> => <<"user">>, <<"parts">> => [#{<<"text">> => Content}]} | AccTurns], AccSys};
            _ ->
                throw({ai_error, invalid_input})
        end
    end, {[], []}, Messages),
    {lists:reverse(Turns), lists:reverse(Systems)}.

apply_json_config(_, false, _, Gen) -> Gen;
apply_json_config(prompt_only, true, _, Gen) -> Gen;
apply_json_config(json_object, true, _, Gen) ->
    Gen#{<<"responseMimeType">> => <<"application/json">>};
apply_json_config(json_schema, true, Schema, Gen) when is_map(Schema) ->
    Gen#{<<"responseMimeType">> => <<"application/json">>,
         <<"responseJsonSchema">> => Schema};
apply_json_config(json_schema, true, undefined, Gen) ->
    Gen#{<<"responseMimeType">> => <<"application/json">>};
apply_json_config(_, _, _, _) ->
    throw({ai_error, invalid_profile}).

auth_headers(P) ->
    case proplists:get_value(api_key, P, {env, "GEMINI_API_KEY"}) of
        none -> throw({ai_error, missing_api_key});
        {env, Name} when is_list(Name) ->
            case os:getenv(Name) of
                false -> throw({ai_error, missing_api_key});
                Key -> api_key_header(Key)
            end;
        {secret, Name} when is_atom(Name); is_binary(Name) ->
            case secrets:retrieve_decrypt(Name) of
                {ok, Key} -> api_key_header(Key);
                _ -> throw({ai_error, missing_api_key})
            end;
        _ -> throw({ai_error, invalid_profile})
    end.

api_key_header(Key0) ->
    Key = text(Key0),
    require(byte_size(Key) > 0 andalso byte_size(Key) =< 8192, missing_api_key),
    require(binary:match(Key, [<<"\r">>, <<"\n">>, <<0>>]) =:= nomatch, missing_api_key),
    [{<<"x-goog-api-key">>, Key}].

request(#{host := Host, port := Port, path := Base, transport := Transport},
        Suffix, Headers, Body, P, Deadline) ->
    Opts = #{transport => Transport, protocols => [http], retry => 0,
             connect_timeout => remaining(Deadline),
             domain_lookup_timeout => remaining(Deadline)},
    case damage_gun:open(Host, Port, Opts) of
        {ok, Conn} ->
            try
                case gun:await_up(Conn, remaining(Deadline)) of
                    {ok, _} -> ok;
                    _ -> throw({ai_error, transport_failed})
                end,
                Ref = gun:post(Conn, <<Base/binary, Suffix/binary>>, Headers, Body, #{flow => 1}),
                Limit = proplists:get_value(max_response_bytes, P, 1048576),
                receive_headers(Conn, Ref, Limit, Deadline)
            after
                try gun:close(Conn) catch _:_ -> ok end,
                try gun:flush(Conn) catch _:_ -> ok end
            end;
        _ -> throw({ai_error, transport_failed})
    end.

receive_headers(Conn, Ref, Limit, Deadline) ->
    case gun:await(Conn, Ref, remaining(Deadline)) of
        {inform, _, _} -> receive_headers(Conn, Ref, Limit, Deadline);
        {response, nofin, Status, _} when Status >= 200, Status < 300 ->
            receive_body(Conn, Ref, Limit, Deadline, 0, []);
        {response, fin, Status, _} when Status >= 200, Status < 300 ->
            throw({ai_error, empty_output});
        {response, _, Status, _} -> throw({ai_error, {http_status, Status}});
        {error, timeout} -> throw({ai_error, timeout});
        _ -> throw({ai_error, transport_failed})
    end.

receive_body(Conn, Ref, Limit, Deadline, Size, Chunks) ->
    case gun:await(Conn, Ref, remaining(Deadline)) of
        {data, Fin, Chunk} ->
            NewSize = Size + byte_size(Chunk),
            require(NewSize =< Limit, response_too_large),
            case Fin of
                fin -> iolist_to_binary(lists:reverse([Chunk | Chunks]));
                nofin ->
                    gun:update_flow(Conn, Ref, 1),
                    receive_body(Conn, Ref, Limit, Deadline, NewSize, [Chunk | Chunks])
            end;
        {trailers, _} -> iolist_to_binary(lists:reverse(Chunks));
        {error, timeout} -> throw({ai_error, timeout});
        _ -> throw({ai_error, transport_failed})
    end.

remaining(Deadline) ->
    Left = Deadline - erlang:monotonic_time(millisecond),
    require(Left > 0, timeout),
    Left.

-spec decode(atom(), binary(), map()) -> map().
decode(embedding, Model, #{<<"embedding">> := #{<<"values">> := Values}})
  when is_list(Values), Values =/= [] ->
    require(lists:all(fun is_number/1, Values), invalid_backend_response),
    #{embedding => Values, model => Model, usage => #{}};
decode(chat, FallbackModel, #{<<"candidates">> := [Candidate | _]} = Body) when is_map(Candidate) ->
    Finish = maps:get(<<"finishReason">>, Candidate, <<"STOP">>),
    require(Finish =:= <<"STOP">>, incomplete_output),
    Content = maps:get(<<"content">>, Candidate, #{}),
    Parts = maps:get(<<"parts">>, Content, []),
    require(is_list(Parts) andalso Parts =/= [], empty_output),
    Texts = [T || #{<<"text">> := T} = Part <- Parts,
                  is_binary(T), maps:get(<<"thought">>, Part, false) =/= true],
    Text = iolist_to_binary(Texts),
    require(byte_size(Text) > 0, empty_output),
    Model = case maps:get(<<"modelVersion">>, Body, FallbackModel) of
        M when is_binary(M), byte_size(M) > 0 -> M;
        _ -> FallbackModel
    end,
    UsageMeta = maps:get(<<"usageMetadata">>, Body, #{}),
    Usage0 = #{input_tokens => maps:get(<<"promptTokenCount">>, UsageMeta, undefined),
               output_tokens => maps:get(<<"candidatesTokenCount">>, UsageMeta, undefined),
               total_tokens => maps:get(<<"totalTokenCount">>, UsageMeta, undefined)},
    Usage = maps:filter(fun(_, V) -> is_integer(V) andalso V >= 0 end, Usage0),
    #{text => Text, model => Model, usage => Usage};
decode(_, _, _) ->
    throw({ai_error, invalid_backend_response}).
