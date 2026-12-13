%% DJ inference runs in the session's cancellable planning worker.
%% Configured backend endpoints and credentials never come from model output.
-module(erm_dj_model).
-export([request/4]).

request(System, Text, Schema, Opts) ->
    case route(Opts) of
        invalid -> {error, {ecai, invalid_configuration}};
        Route ->
            Backend = case Route of ollama -> ollama; _ -> ecai end,
            case maps:get(intent_progress, Opts, undefined) of
                F when is_function(F, 1) -> F(Backend);
                _ -> ok
            end,
            try
                case Route of
                    pool -> pool(System, Text, Schema, Opts);
                    gateway -> chat(gateway, System, Text, Schema, Opts);
                    ollama -> chat(ollama, System, Text, Schema, ollama_options(Opts))
                end
            catch
                throw:{model_error, Reason} -> {error, {Backend, Reason}};
                exit:{noproc, _} -> {error, {Backend, unavailable}};
                exit:{timeout, _} -> {error, {Backend, timeout}};
                _:_ -> {error, {Backend, invalid_configuration}}
            end
    end.

route(Opts) ->
    Mode = maps:get(intent_backend, Opts, auto),
    case Mode of
        ollama -> ollama;
        _ when Mode =:= auto; Mode =:= ecai ->
            case {maps:is_key(ecai_url, Opts), whereis(ecai_ollama_pool),
                  maps:is_key(ecai_model, Opts) orelse maps:is_key(ecai_token_env, Opts)
                      orelse os:getenv("ECAI_OLLAMA_API_KEY", "") =/= ""} of
                {true, _, _} -> gateway;
                {_, Pid, _} when is_pid(Pid) -> pool;
                {_, _, true} -> gateway;
                _ when Mode =:= ecai -> gateway;
                _ -> ollama
            end;
        _ -> invalid
    end.

pool(System, Text, Schema, Opts) ->
    Budget = budget(ecai, Opts),
    %% Some providers only support JSON mode. Include the field definitions in
    %% their instruction as well and validate the public DJ schema on return.
    Instruction = instruction(System, Schema),
    Options = #{system => Instruction, format => Schema, temperature => 0,
                timeout => Budget, connect_timeout => min(Budget, 3000),
                queue_timeout_ms => min(1000, max(1, Budget div 10)), cluster_attempts => 1,
                max_output_tokens => 256, max_response_bytes => 65536, enforce_node_limits => true},
    Selection = case maps:find(ecai_model, Opts) of
        {ok, Model} -> Options#{model => text_option(Model)};
        error -> Options
    end,
    case ecai_ollama_pool:generate_json(chat, Text, Selection) of
        {ok, Map, _Meta} when is_map(Map), map_size(Map) =< 16 -> {ok, jsx:encode(Map)};
        {error, {inference_queue_timeout, _, _, _}} -> fail(busy);
        {error, {no_eligible_inference_node, _, _, _}} -> fail(model_unavailable);
        {error, {inference_uncertain, _, _, _, _}} -> fail(pending);
        {error, _} -> fail(request_failed);
        _ -> fail(invalid_response)
    end.

chat(Route, System, Text, Schema, Opts) ->
    {Url, Headers, Model, TLS} = endpoint(Route, Opts),
    Budget = budget(Route, Opts),
    Request = #{model => Model, stream => false,
                messages => [#{role => <<"system">>, content => instruction(System, Schema)},
                             #{role => <<"user">>, content => Text}]},
    Body = case Route of
        ollama -> Request#{format => Schema, options => #{temperature => 0, num_predict => 256},
                           think => false,
                           keep_alive => text_option(maps:get(keep_alive, Opts, <<"10m">>))};
        gateway -> Request
    end,
    %% Dedicated direct profile keeps local requests out of an ambient build proxy.
    {ok, _} = application:ensure_all_started(inets),
    case inets:start(httpc, [{profile, ?MODULE}]) of
        {ok, _} -> ok;
        {error, {already_started, _}} -> ok;
        _ -> fail(unavailable)
    end,
    Http = [{autoredirect, false}, {timeout, Budget}, {connect_timeout, min(Budget, 3000)} | TLS],
    Response = [{body_format, binary}, {socket_opts, [{nodelay, true}]},
                {max_body_size, 65536}, {max_header_size, 16384}],
    case httpc:request(post, {Url, Headers, "application/json", jsx:encode(Body)},
                        Http, Response, ?MODULE) of
        {ok, {{_, 200, _}, _, Bin}} when byte_size(Bin) =< 65536 -> decode_content(Bin);
        {ok, {{_, S, _}, _, _}} when S =:= 401; S =:= 403 -> fail(unauthorized);
        {ok, {{_, 402, _}, _, _}} -> fail(insufficient_balance);
        {ok, {{_, 404, _}, _, _}} -> fail(model_unavailable);
        {ok, {{_, 409, _}, _, _}} -> fail(pending);
        {ok, {{_, 429, _}, _, _}} -> fail(busy);
        {ok, {{_, 503, _}, _, _}} -> fail(unavailable);
        {ok, _} -> fail(request_failed);
        {error, timeout} -> fail(timeout);
        {error, _} -> fail(unavailable)
    end.

endpoint(gateway, Opts) ->
    Model = text_option(maps:get(ecai_model, Opts, <<"ecai/chat:latest">>)),
    Name = binary_to_list(text_option(maps:get(ecai_token_env, Opts, <<"ECAI_OLLAMA_API_KEY">>))),
    Token = case os:getenv(Name) of false -> fail(unauthorized); "" -> fail(unauthorized); T -> T end,
    Base = maps:get(ecai_url, Opts, <<"http://127.0.0.1:9003">>),
    case erm_chat_api:config(#{base_url => Base, token => Token}) of
        {ok, #{base_url := Origin, host := Host, scheme := Scheme}} ->
            TLS = case Scheme of
                <<"http">> -> [];
                <<"https">> ->
                    {ok, _} = application:ensure_all_started(ssl),
                    [{ssl, [{verify, verify_peer}, {cacerts, public_key:cacerts_get()},
                            {server_name_indication, binary_to_list(Host)},
                            {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}]}]
            end,
            Key = binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(16))),
            {binary_to_list(<<Origin/binary, "/api/chat">>),
             [{"authorization", "Bearer " ++ Token}, {"idempotency-key", Key}], Model, TLS};
        _ -> fail(invalid_configuration)
    end;
endpoint(ollama, Opts) ->
    Host = text_option(maps:get(ollama_host, Opts, <<"127.0.0.1">>)),
    Port = maps:get(ollama_port, Opts, 11434),
    true = is_integer(Port) andalso Port > 0 andalso Port < 65536,
    Url = uri_string:recompose(#{scheme => <<"http">>, host => Host, port => Port, path => <<"/api/chat">>}),
    {binary_to_list(Url), [], text_option(maps:get(model, Opts, <<"qwen3:1.7b">>)), []}.

instruction(System, Schema) ->
    iolist_to_binary([System, <<"\nJSON schema: ">>, jsx:encode(Schema)]).

ollama_options(Opts) ->
    Whisper = as_map(application:get_env(erm, whisper_trigger, #{})),
    Voice = as_map(maps:get(voice, Whisper, #{})),
    maps:merge(maps:with([model, ollama_host, ollama_port, ollama_timeout_ms, keep_alive], Voice), Opts).

as_map(Map) when is_map(Map) -> Map;
as_map(List) when is_list(List) -> maps:from_list([Pair || {_, _} = Pair <- List]);
as_map(_) -> #{}.

budget(Backend, Opts) ->
    {Key, Default, Max} = case Backend of
        ollama -> {ollama_timeout_ms, 12000, 15000};
        _ -> {ecai_timeout_ms, 45000, 55000}
    end,
    Timeout = case maps:get(Key, Opts, Default) of
        N when is_integer(N), N >= 1000 -> min(N, Max);
        _ -> Default
    end,
    case maps:get(plan_timeout_ms, Opts, 60000) of
        Plan when is_integer(Plan), Plan >= 1000 -> min(Timeout, Plan - 250);
        _ -> Timeout
    end.

text_option(Value) ->
    B = unicode:characters_to_binary(Value),
    true = is_binary(B) andalso byte_size(B) > 0 andalso byte_size(B) =< 1024,
    nomatch = re:run(B, <<"[\\x00-\\x1f\\x7f]">>),
    B.

decode_content(Bin) ->
    try jsx:decode(Bin, [return_maps]) of
        #{<<"message">> := #{<<"content">> := Content} = Message}
          when is_binary(Content), byte_size(Content) > 0, byte_size(Content) =< 8192 ->
            case maps:get(<<"tool_calls">>, Message, []) of
                [] -> {ok, Content};
                _ -> fail(invalid_response)
            end;
        _ -> fail(invalid_response)
    catch error:_ -> fail(invalid_response) end.

fail(Reason) -> throw({model_error, Reason}).
