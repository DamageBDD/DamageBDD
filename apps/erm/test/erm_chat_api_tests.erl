%% These tests exercise the real Gun transport against a loopback HTTP fixture.
%% No ECAI account, external server, model provider or GTK display is required.
-module(erm_chat_api_tests).
-include_lib("eunit/include/eunit.hrl").

account_login_fetches_token_without_bearer_header_test() ->
    with_server(json(200, #{access_token => <<"temporary-session-token">>, token_type => <<"Bearer">>}),
        fun(Config, Ref) ->
            {ok, #{<<"access_token">> := <<"temporary-session-token">>}} =
                erm_chat_api:login(Config#{token => <<>>}, <<"user@example.com">>, <<"private-password">>),
            Request = received(Ref),
            ?assertMatch(<<"POST /accounts/auth/ HTTP/1.1\r\n", _/binary>>, Request),
            ?assertEqual(nomatch, binary:match(Request, <<"authorization:">>)),
            ?assertEqual(#{<<"username">> => <<"user@example.com">>,
                           <<"password">> => <<"private-password">>}, request_json(Request))
        end).

account_login_rejects_bad_tokens_and_sanitizes_errors_test() ->
    with_server(json(200, #{access_token => <<"broken\n token">>}), fun(Config, Ref) ->
        ?assertMatch({error, #{kind := invalid_response}},
                     erm_chat_api:login(Config, <<"x@y.z">>, <<"secret">>)),
        _ = received(Ref)
    end),
    with_server(json(401, #{error => <<"private-password">>}), fun(Config, Ref) ->
        {error, Error} = erm_chat_api:login(Config, <<"x@y.z">>, <<"private-password">>),
        ?assertMatch(#{kind := unauthorized, status := 401, uncertain := false}, Error),
        ?assertEqual(nomatch, binary:match(term_to_binary(Error), <<"private-password">>)),
        _ = received(Ref)
    end),
    ?assertMatch({error, #{kind := invalid_credentials}},
                 erm_chat_api:login(#{}, <<>>, <<"password">>)).

configuration_test() ->
    {ok, C} = erm_chat_api:config(#{}),
    ?assertEqual(<<"http://127.0.0.1:9003">>, maps:get(base_url, C)),
    ?assertEqual(120000, maps:get(timeout_ms, C)),
    ?assertEqual(330000, maps:get(reply_timeout_ms, C)),
    ?assertMatch({ok, #{reply_timeout_ms := 2000}}, erm_chat_api:config(#{timeout_ms => 2000})),
    ?assertMatch({ok, #{reply_timeout_ms := 350000}},
        erm_chat_api:config(#{timeout_ms => 2000, reply_timeout_ms => 350000})),
    ?assertMatch({error, _}, erm_chat_api:config(#{reply_timeout_ms => 0})),
    ?assertMatch({ok, _}, erm_chat_api:config(C)),
    ?assertMatch({ok, #{host := <<"127.0.0.1">>}},
                 erm_chat_api:config(#{base_url => <<"http://localhost:9003/">>})),
    ?assertMatch({ok, _}, erm_chat_api:config(#{base_url => <<"https://ecai.example/prefix/">>})),
    ?assertMatch({ok, #{host := <<"localhost">>, scheme := <<"https">>}},
                 erm_chat_api:config(#{base_url => <<"https://localhost:9003">>})),
    ?assertMatch({ok, _}, erm_chat_api:config(#{base_url => <<"http://[::1]:9003">>})),
    ?assertMatch({error, #{kind := auth_required, uncertain := false}}, erm_chat_api:list(C)).

configuration_rejects_credential_leaks_test() ->
    Unsafe = [<<"http://example.com">>, <<"https://user:secret@example.com">>,
              <<"https://example.com/?token=secret">>, <<"https://example.com/#secret">>,
              <<"https://example.com/\r\nx-evil: value">>, <<"file:///tmp/ecai">>],
    [?assertMatch({error, #{kind := configuration}}, erm_chat_api:config(#{base_url => U})) || U <- Unsafe],
    {error, Error} = erm_chat_api:config(#{token => <<"secret\r\nx-evil: value">>}),
    ?assertEqual(nomatch, binary:match(maps:get(message, Error), <<"secret">>)),
    ?assertMatch({error, _}, erm_chat_api:config(#{timeout_ms => 0})),
    ?assertMatch({error, _}, erm_chat_api:config(#{max_response_bytes => 999999999})).

list_authentication_and_prefix_test() ->
    with_server(json(200, #{ok => true, conversations => [conversation()]}),
        fun(Config, Ref) ->
            {ok, #{<<"conversations">> := [_]}} = erm_chat_api:list(Config#{base_url := <<(maps:get(base_url, Config))/binary, "/gateway/">>}),
            Request = received(Ref),
            ?assertMatch(<<"GET /gateway/ecai/conversations?limit=100 HTTP/1.1\r\n", _/binary>>, Request),
            ?assertNotEqual(nomatch, binary:match(Request, <<"authorization: Bearer fixture-token\r\n">>)),
            ?assertEqual(nomatch, binary:match(hd(binary:split(Request, <<"\r\n">>)), <<"fixture-token">>))
        end).

create_personality_and_project_test() ->
    with_server(json(201, #{ok => true, conversation => conversation()}),
        fun(Config, Ref) ->
            {ok, _} = erm_chat_api:create(Config#{project_id => <<"p_1">>},
                                          #{title => <<"New chat">>, personality_ref => <<"default">>}),
            Request = received(Ref),
            ?assertMatch(<<"POST /ecai/conversations HTTP/1.1\r\n", _/binary>>, Request),
            ?assertEqual(#{<<"title">> => <<"New chat">>, <<"personality_ref">> => <<"default">>,
                           <<"project_id">> => <<"p_1">>}, request_json(Request))
        end).

message_exact_contract_and_unicode_test() ->
    Text = unicode:characters_to_binary([16#1F680, $\s, $H, $i]),
    with_server(json(200, reply()), fun(Config, Ref) ->
        {ok, #{<<"reply">> := <<"Hello">>}} = erm_chat_api:send(Config#{indexes => []}, <<"c_1">>, Text),
        Request = received(Ref),
        ?assertMatch(<<"POST /ecai/conversations/c_1/messages HTTP/1.1\r\n", _/binary>>, Request),
        ?assertEqual(#{<<"message">> => Text, <<"indexes">> => []}, request_json(Request))
    end).

indexed_requests_keep_the_existing_contract_test() ->
    lists:foreach(fun({Mode, Body}) ->
        with_server(json(200, reply()), fun(Config, Ref) ->
            {ok, _} = erm_chat_api:send(Config#{indexes => Mode}, <<"c_1">>, <<"hello">>),
            ?assertEqual(Body, request_json(received(Ref)))
        end)
    end, [{all, #{<<"message">> => <<"hello">>}},
          {[<<"shared">>, <<"shared">>], #{<<"message">> => <<"hello">>, <<"indexes">> => [<<"shared">>]}}]).

direct_mode_checks_support_and_sends_explicit_scope_test() ->
    lists:foreach(fun(Mode) ->
        with_server([direct_support(), json(200, direct_reply())], fun(Config, Ref) ->
            {ok, C} = erm_chat_api:config(Config#{indexes => Mode}),
            ?assertEqual(none, maps:get(indexes, C)),
            ?assertMatch({ok, #{<<"reply">> := <<"Hello">>}}, erm_chat_api:send(C, <<"c_1">>, <<"hello">>)),
            Check = received(Ref),
            ?assertMatch(<<"GET /ecai/chat HTTP/1.1\r\n", _/binary>>, Check),
            ?assertEqual(nomatch, binary:match(Check, <<"authorization:">>)),
            ?assertEqual(nomatch, binary:match(Check, <<"hello">>)),
            Request = received(Ref),
            ?assertMatch(<<"POST /ecai/conversations/c_1/messages HTTP/1.1\r\n", _/binary>>, Request),
            ?assertNotEqual(nomatch, binary:match(Request, <<"authorization: Bearer fixture-token\r\n">>)),
            ?assertEqual(#{<<"message">> => <<"hello">>, <<"indexes">> => <<"none">>}, request_json(Request))
        end)
    end, [none, <<"none">>]).

direct_mode_withholds_prompt_from_old_servers_test() ->
    lists:foreach(fun(Health) ->
        with_server([json(200, Health), json(200, direct_reply())], fun(Config, Ref) ->
            ?assertMatch({error, #{kind := unsupported, uncertain := false}},
                erm_chat_api:send(Config#{indexes => none}, <<"c_1">>, <<"private prompt">>)),
            ?assertMatch(<<"GET /ecai/chat HTTP/1.1\r\n", _/binary>>, received(Ref)),
            receive {Ref, _} -> ?assert(false) after 20 -> ok end
        end)
    end, [#{status => <<"ok">>}, #{retrieval => #{direct_chat => false}},
          #{retrieval => #{direct_chat => <<"true">>}}]).

direct_mode_requires_confirmation_without_retry_test() ->
    Invalid = [reply(), (reply())#{selection => #{mode => <<"all">>}},
               maps:remove(retrieval, direct_reply()),
               (reply())#{selection => #{mode => <<"none">>, indexes => [<<"shared">>]}},
               (direct_reply())#{retrieval := #{count => 1}},
               (direct_reply())#{retrieval := #{selection => #{mode => <<"selected">>}}},
               (direct_reply())#{reply := <<"not the saved reply">>}],
    lists:foreach(fun(BadReply) ->
        with_server([direct_support(), json(200, BadReply), json(200, reply())], fun(Config, Ref) ->
            ?assertMatch({error, #{kind := invalid_response, uncertain := true}},
                erm_chat_api:send(Config#{indexes => none}, <<"c_1">>, <<"hello">>)),
            _ = received(Ref), _ = received(Ref),
            receive {Ref, _} -> ?assert(false) after 20 -> ok end
        end)
    end, Invalid).

direct_mode_failure_does_not_suggest_switching_to_direct_test() ->
    Failure = json(503, #{ok => false, error => <<"knowledge_unavailable">>}),
    with_server([direct_support(), Failure], fun(Config, Ref) ->
        {error, E} = erm_chat_api:send(Config#{indexes => none}, <<"c_1">>, <<"hello">>),
        ?assertMatch(#{status := 503, uncertain := true}, E),
        ?assertEqual(nomatch, binary:match(maps:get(message, E), <<"Direct">>)),
        _ = received(Ref), _ = received(Ref)
    end).

message_validation_before_network_test() ->
    Config = #{token => <<"fixture-token">>},
    ?assertMatch({error, #{kind := message_too_large, uncertain := false}},
        erm_chat_api:send(Config, <<"c_1">>, binary:copy(<<"x">>, 16385))),
    ?assertMatch({error, #{kind := invalid_message, uncertain := false}},
        erm_chat_api:send(Config, <<"c_1">>, <<" \n\t">>)),
    ?assertMatch({error, #{kind := invalid_message}}, erm_chat_api:send(Config, <<"c_1">>, <<255>>)),
    ?assertMatch({error, #{kind := invalid_request}}, erm_chat_api:create(Config, #{model => <<"not-an-api-field">>})),
    ?assertMatch({error, #{kind := invalid_request}}, erm_chat_api:update(Config, <<"c_1">>, #{})).

identifier_is_one_encoded_path_segment_test() ->
    Id = <<"id/../?x=#">>,
    with_server(json(200, #{ok => true, conversation => (conversation())#{id := Id}, messages => []}),
        fun(Config, Ref) ->
            {ok, _} = erm_chat_api:get(Config, Id),
            ?assertMatch(<<"GET /ecai/conversations/id%2F..%2F%3Fx%3D%23 HTTP/1.1\r\n", _/binary>>, received(Ref))
        end).

search_and_patch_and_delete_test() ->
    with_server(json(200, #{ok => true, results => [#{conversation_id => <<"c_1">>, title => <<"New chat">>}]}),
        fun(Config, Ref) ->
            {ok, _} = erm_chat_api:search(Config, <<"hello">>),
            ?assertEqual(#{<<"query">> => <<"hello">>, <<"limit">> => 100}, request_json(received(Ref)))
        end),
    with_server(json(200, #{ok => true, conversation => conversation()}),
        fun(Config, Ref) ->
            {ok, _} = erm_chat_api:update(Config, <<"c_1">>, #{pinned => true, title => <<"Renamed">>}),
            Request = received(Ref),
            ?assertMatch(<<"PATCH /ecai/conversations/c_1 HTTP/1.1\r\n", _/binary>>, Request),
            ?assertEqual(#{<<"pinned">> => true, <<"title">> => <<"Renamed">>}, request_json(Request))
        end),
    with_server(json(200, #{ok => true, deleted => true}), fun(Config, Ref) ->
        {ok, _} = erm_chat_api:delete(Config, <<"c_1">>),
        ?assertMatch(<<"DELETE /ecai/conversations/c_1 HTTP/1.1\r\n", _/binary>>, received(Ref))
    end).

personalities_and_projects_test() ->
    with_server(json(200, #{ok => true, items => [#{ref => <<"default">>, name => <<"ECAI">>}]}),
        fun(Config, Ref) ->
            {ok, _} = erm_chat_api:personalities(Config),
            ?assertMatch(<<"GET /ecai/conversations/personalities HTTP/1.1\r\n", _/binary>>, received(Ref))
        end),
    with_server(json(200, #{ok => true, projects => []}), fun(Config, Ref) ->
        {ok, _} = erm_chat_api:projects(Config),
        ?assertMatch(<<"GET /ecai/projects HTTP/1.1\r\n", _/binary>>, received(Ref))
    end).

error_statuses_are_sanitized_test() ->
    with_server(json(401, #{error => <<"secret-token secret-prompt">>}), fun(Config, Ref) ->
        {error, E} = erm_chat_api:send(Config, <<"c_1">>, <<"hello">>),
        ?assertMatch(#{kind := unauthorized, status := 401, uncertain := false}, E),
        ?assertEqual(nomatch, binary:match(maps:get(message, E), <<"secret">>)),
        _ = received(Ref)
    end),
    with_server(json(503, #{ok => false, error => <<"chat_unavailable">>}), fun(Config, Ref) ->
        ?assertMatch({error, #{kind := server, status := 503, uncertain := true}},
                     erm_chat_api:send(Config, <<"c_1">>, <<"hello">>)),
        _ = received(Ref)
    end).

chat_failures_are_actionable_and_sanitized_test() ->
    lists:foreach(fun({Status, Code, Hint, Uncertain}) ->
        Response = json(Status, #{ok => false, error => Code, reason => <<"private detail">>}),
        with_server(Response, fun(Config, Ref) ->
            {error, E} = erm_chat_api:send(Config, <<"c_1">>, <<"hello">>),
            ?assertMatch(#{status := Status, uncertain := Uncertain}, E),
            ?assertNotEqual(nomatch, binary:match(maps:get(message, E), Hint)),
            ?assertEqual(nomatch, binary:match(term_to_binary(E), <<"private detail">>)),
            _ = received(Ref)
        end)
    end, [{503, <<"knowledge_unavailable">>, <<"Direct">>, true},
          {503, <<"funded_indexes_unavailable">>, <<"Direct">>, true},
          {400, <<"invalid_index_selection">>, <<"Direct">>, false},
          {503, <<"node_compute_unavailable">>, <<"compute">>, true},
          {502, <<"compute_failed">>, <<"billing">>, true},
          {401, <<"authenticated_account_required">>, <<"token">>, true},
          {413, <<"message_too_large">>, <<"history">>, true},
          {402, <<"insufficient_damage">>, <<"payment">>, true},
          {409, <<"account_compute_busy">>, <<"Refresh">>, true}]).

redirect_is_not_followed_test() ->
    Response = <<"HTTP/1.1 307 Temporary Redirect\r\nLocation: https://should-never-be-contacted.invalid/\r\nContent-Length: 0\r\n\r\n">>,
    with_server(Response, fun(Config, Ref) ->
        ?assertMatch({error, #{kind := redirect, status := 307}}, erm_chat_api:list(Config)),
        _ = received(Ref)
    end).

invalid_success_response_remains_uncertain_test() ->
    with_server(json(200, #{ok => true, reply => <<"missing durable messages">>}), fun(Config, Ref) ->
        ?assertMatch({error, #{kind := invalid_response, uncertain := true}},
                     erm_chat_api:send(Config, <<"c_1">>, <<"hello">>)),
        _ = received(Ref)
    end),
    with_server(<<"HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\noops">>, fun(Config, Ref) ->
        ?assertMatch({error, #{kind := invalid_response}}, erm_chat_api:list(Config)),
        _ = received(Ref)
    end).

durable_sequence_and_scope_validation_test() ->
    U = message(1, <<"user">>, <<"hello">>),
    A = message(2, <<"assistant">>, <<"Hello">>),
    Invalid = [[maps:remove(seq, U)], [U, U], [A, U],
               [U#{conversation_id := <<"another_conversation">>}],
               [U#{role := <<"tool">>}]],
    lists:foreach(fun(Messages) ->
        with_server(json(200, #{ok => true, conversation => conversation(), messages => Messages}),
            fun(Config, Ref) ->
                ?assertMatch({error, #{kind := invalid_response, uncertain := false}},
                             erm_chat_api:get(Config, <<"c_1">>)),
                _ = received(Ref)
            end)
    end, Invalid),
    with_server(json(200, #{ok => true, conversation => conversation(), messages => [U, A]}),
        fun(Config, Ref) ->
            ?assertMatch({ok, #{<<"messages">> := [_, _]}}, erm_chat_api:get(Config, <<"c_1">>)),
            _ = received(Ref)
        end).

unsaved_reply_requires_explicit_failure_and_verified_scope_test() ->
    R = (maps:remove(assistant_message, reply()))#{history_saved => false},
    D = (maps:remove(assistant_message, direct_reply()))#{history_saved => false},
    with_server(json(200, R), fun(Config, Ref) ->
        ?assertMatch({ok, #{<<"history_saved">> := false, <<"reply">> := <<"Hello">>}},
            erm_chat_api:send(Config, <<"c_1">>, <<"hello">>)),
        _ = received(Ref)
    end),
    with_server([direct_support(), json(200, D)], fun(Config, Ref) ->
        ?assertMatch({ok, #{<<"history_saved">> := false, <<"reply">> := <<"Hello">>}},
            erm_chat_api:send(Config#{indexes => none}, <<"c_1">>, <<"hello">>)),
        _ = received(Ref), _ = received(Ref)
    end),
    with_server([direct_support(), json(200, R)], fun(Config, Ref) ->
        ?assertMatch({error, #{kind := invalid_response, uncertain := true}},
            erm_chat_api:send(Config#{indexes => none}, <<"c_1">>, <<"hello">>)),
        _ = received(Ref), _ = received(Ref)
    end).

send_consistency_validation_test() ->
    R = reply(), A = maps:get(assistant_message, R),
    NoAssistant = maps:remove(assistant_message, R),
    Invalid = [NoAssistant, NoAssistant#{history_saved => true}, R#{history_saved => false},
               NoAssistant#{history_saved => false, reply := <<"  ">>},
               NoAssistant#{history_saved => false, user_message := A},
               R#{reply := <<"\t">>, assistant_message := A#{content := <<"\t">>}},
               R#{assistant_message := A#{seq := 1}},
               R#{assistant_message := A#{role := <<"user">>}},
               R#{assistant_message := A#{conversation_id := <<"another_conversation">>}},
               R#{reply := <<"does not match stored assistant message">>}],
    lists:foreach(fun(Reply) ->
        with_server(json(200, Reply), fun(Config, Ref) ->
            ?assertMatch({error, #{kind := invalid_response, uncertain := true}},
                         erm_chat_api:send(Config, <<"c_1">>, <<"hello">>)),
            _ = received(Ref)
        end)
    end, Invalid),
    %% Concurrent browser clients may append other turns during generation.
    with_server(json(200, R#{assistant_message := A#{seq := 3, id := <<"c_1:3">>}}),
        fun(Config, Ref) ->
            ?assertMatch({ok, _}, erm_chat_api:send(Config, <<"c_1">>, <<"hello">>)),
            _ = received(Ref)
        end).

response_is_bound_to_requested_conversation_test() ->
    with_server(json(200, #{ok => true, conversation => (conversation())#{id := <<"another_conversation">>}, messages => []}),
        fun(Config, Ref) ->
            ?assertMatch({error, #{kind := invalid_response}}, erm_chat_api:get(Config, <<"c_1">>)),
            _ = received(Ref)
        end).

malformed_sidebar_metadata_test() ->
    with_server(json(200, #{ok => true, conversations => [(conversation())#{pinned => <<"wrong type">>}]}),
        fun(Config, Ref) ->
            ?assertMatch({error, #{kind := invalid_response}}, erm_chat_api:list(Config)),
            _ = received(Ref)
        end).

declared_response_limit_test() ->
    with_server(<<"HTTP/1.1 200 OK\r\nContent-Length: 9000\r\n\r\n">>, fun(Config, Ref) ->
        ?assertMatch({error, #{kind := response_too_large}},
                     erm_chat_api:list(Config#{max_response_bytes => 1024})),
        _ = received(Ref)
    end).

chunked_response_limit_test() ->
    Bytes = binary:copy(<<"x">>, 2048),
    Response = <<"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n800\r\n", Bytes/binary, "\r\n0\r\n\r\n">>,
    with_server(Response, fun(Config, Ref) ->
        ?assertMatch({error, #{kind := response_too_large}},
                     erm_chat_api:list(Config#{max_response_bytes => 1024})),
        _ = received(Ref)
    end).

reply_deadline_allows_time_for_account_compute_test() ->
    with_server(fun(Socket) ->
        receive after 200 -> ok end,
        gen_tcp:send(Socket, json(200, reply()))
    end, fun(Config, Ref) ->
        C = Config#{timeout_ms => 100, reply_timeout_ms => 2000},
        ?assertMatch({ok, #{<<"reply">> := <<"Hello">>}},
            erm_chat_api:send(C, <<"c_1">>, <<"hello">>)),
        ?assertEqual(#{<<"message">> => <<"hello">>}, request_json(received(Ref)))
    end).

timeout_does_not_repeat_write_test() ->
    with_server(fun(Socket) ->
        receive finish -> ok after 450 -> ok end,
        gen_tcp:send(Socket, json(200, reply()))
    end, fun(Config, Ref) ->
        ?assertMatch({error, #{kind := timeout, uncertain := true}},
                     erm_chat_api:send(Config#{timeout_ms => 100, connect_timeout_ms => 100}, <<"c_1">>, <<"hello">>)),
        _ = received(Ref),
        receive {Ref, _} -> ?assert(false) after 20 -> ok end
    end).

owner_exit_closes_connection_test() ->
    Owner = self(), Closed = make_ref(),
    with_server(fun(Socket) -> Owner ! {Closed, gen_tcp:recv(Socket, 0, 1500)} end,
      fun(Config, Ref) ->
        {Pid, Mon} = spawn_monitor(fun() -> erm_chat_api:send(Config, <<"c_1">>, <<"hello">>) end),
        _ = received(Ref),
        exit(Pid, kill),
        receive {'DOWN', Mon, process, Pid, killed} -> ok after 2000 -> ?assert(false) end,
        receive {Closed, Result} -> ?assertEqual({error, closed}, Result) after 2000 -> ?assert(false) end
      end).

conversation() -> #{id => <<"c_1">>, title => <<"New chat">>, personality_ref => <<"default">>}.
direct_support() -> json(200, #{status => <<"ok">>, retrieval => #{direct_chat => true}}).
direct_reply() ->
    Selection = #{mode => <<"none">>, indexes => []},
    (reply())#{selection => Selection, retrieval => #{selection => Selection, count => 0}}.
reply() -> #{ok => true, reply => <<"Hello">>, conversation => conversation(),
             user_message => message(1, <<"user">>, <<"hello">>),
             assistant_message => message(2, <<"assistant">>, <<"Hello">>)}.
message(Seq, Role, Content) -> #{id => <<"c_1:", (integer_to_binary(Seq))/binary>>,
    conversation_id => <<"c_1">>, seq => Seq, role => Role, content => Content}.

json(Status, Value) ->
    Body = jsx:encode(Value),
    iolist_to_binary([<<"HTTP/1.1 ">>, integer_to_binary(Status), <<" Fixture\r\nContent-Type: application/json\r\nContent-Length: ">>,
                     integer_to_binary(byte_size(Body)), <<"\r\nConnection: close\r\n\r\n">>, Body]).

with_server(Response, Fun) when not is_list(Response) ->
    with_server([Response], Fun);
with_server(Responses, Fun) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {ip, {127, 0, 0, 1}}, {active, false}, {reuseaddr, true}]),
    {ok, {_, Port}} = inet:sockname(Listen),
    Owner = self(), Ref = make_ref(),
    {Pid, Mon} = spawn_monitor(fun() ->
        lists:foreach(fun(Response) ->
            case gen_tcp:accept(Listen, 3000) of
                {ok, Socket} ->
                    Request = read_request(Socket, <<>>),
                    Owner ! {Ref, Request},
                    case is_function(Response, 1) of
                        true -> Response(Socket);
                        false -> gen_tcp:send(Socket, Response)
                    end,
                    gen_tcp:close(Socket);
                _ -> ok
            end
        end, Responses)
    end),
    Config = #{base_url => <<"http://127.0.0.1:", (integer_to_binary(Port))/binary>>,
               token => <<"fixture-token">>, timeout_ms => 2000},
    try Fun(Config, Ref)
    after
        gen_tcp:close(Listen),
        exit(Pid, kill),
        receive {'DOWN', Mon, process, Pid, _} -> ok after 1000 -> ok end,
        erlang:demonitor(Mon, [flush])
    end.

read_request(Socket, Acc) ->
    case binary:split(Acc, <<"\r\n\r\n">>) of
        [Headers, Body] ->
            Lines = binary:split(Headers, <<"\r\n">>, [global]),
            Length = lists:foldl(fun(Line, N) ->
                case binary:split(string:lowercase(Line), <<": ">>) of
                    [<<"content-length">>, Value] -> binary_to_integer(Value);
                    _ -> N
                end
            end, 0, Lines),
            case byte_size(Body) >= Length of
                true -> Acc;
                false -> receive_bytes(Socket, Acc)
            end;
        _ -> receive_bytes(Socket, Acc)
    end.
receive_bytes(Socket, Acc) ->
    {ok, Bytes} = gen_tcp:recv(Socket, 0, 2000), read_request(Socket, <<Acc/binary, Bytes/binary>>).
received(Ref) -> receive {Ref, R} -> R after 2000 -> error(fixture_did_not_receive_request) end.
request_json(Request) -> [_, Body] = binary:split(Request, <<"\r\n\r\n">>), jsx:decode(Body, [return_maps]).
