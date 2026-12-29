%% Real JSON handlers, durable store, worker and account routing. No live
%% accounts, providers, payments or knowledge services are needed.
-module(ecai_direct_chat_tests).
-include_lib("eunit/include/eunit.hrl").

direct_chat_test_() ->
    {setup, fun setup/0, fun cleanup/1, [
        fun direct_single_turn/0,
        fun direct_thread/0,
        fun personal_connector/0,
        fun rejected_requests/0,
        fun ordinary_chats/0,
        fun saved_learning/0,
        fun private_recall/0,
        fun interleaved_answers/0,
        fun strict_scopes/0,
        fun slow_retrieval/0,
        fun empty_answers/0,
        fun long_answers/0,
        fun parallel_workers/0,
        fun indexed_requests/0,
        fun payment_failure/0
    ]}.

setup() ->
    Root = filename:join(os:getenv("TMPDIR", "/tmp"),
        "ecai-direct-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    Previous = application:get_env(ecai, conversation_history_dir),
    ok = application:set_env(ecai, conversation_history_dir, Root),
    {ok, Store} = ecai_conversation_store:start_link(),
    {ok, Worker} = ecai_chat:start_link([]),
    Mocks = [cowboy_req, damage_auth, damage_gun, poolboy, ecai_personalities, ecai_index_pool,
             ecai_account_compute, ecai_compute_meter, ecai_ollama_pool],
    ok = meck:new(Mocks, [non_strict]),
    ok = meck:new(ecai_knowledge, [passthrough]),
    ok = meck:expect(ecai_index_pool, knowledge_manifests, fun(_) -> [] end),
    ok = meck:expect(poolboy, transaction, fun(ecai_chat, F) -> F(Worker) end),
    ok = meck:expect(cowboy_req, binding, fun(id, Req) -> maps:get(id, Req) end),
    ok = meck:expect(cowboy_req, read_body, fun(Req, _) -> {ok, maps:get(body, Req), Req} end),
    ok = meck:expect(cowboy_req, header, fun(<<"idempotency-key">>, _, _) -> <<"key-1">> end),
    ok = meck:expect(cowboy_req, reply, fun(Status, _, Body, _) -> {Status, Body} end),
    ok = meck:expect(damage_auth, authenticated_account, fun
        (#{owner := Owner}) -> {ok, Owner};
        (_) -> {error, unauthenticated}
    end),
    ok = meck:expect(ecai_personalities, resolve_personality, fun
        (_, <<"default">> = Ref) -> {ok, #{ref => Ref, system_prompt => <<>>}};
        (<<"alice">>, <<"mentor">> = Ref) -> {ok, #{ref => Ref, system_prompt => <<"Tutor style">>}};
        (_, _) -> {error, personality_not_owned}
    end),
    ok = meck:expect(ecai_account_compute, checkout, fun
        (<<"alice">>) -> {ok, node};
        (<<"bob">>) -> {ok, lease, #{provider => ollama, host => "provider.invalid",
            port => 11434, model => <<"private">>, auth => none}, #{}}
    end),
    ok = meck:expect(ecai_account_compute, release, fun(lease) -> ok end),
    ok = meck:expect(ecai_account_compute, snapshot, fun(<<"alice">>) ->
        {ok, #{<<"mode">> => <<"node">>}}
    end),
    ok = meck:expect(ecai_ollama_pool, status, fun() ->
        #{nodes => [#{roles => [chat], default_model => <<"fixture">>}]}
    end),
    ok = answer(<<"Generated reply">>),
    ok = meck:expect(ecai_compute_meter, run, fun(<<"alice">>, <<"key-1">>, _, Generate) ->
        {ok, Generate(), #{receipt_id => <<"paid">>}}
    end),
    ok = meck:expect(ecai_ollama_pool, chat_messages, fun(chat, _, _) -> {ok, <<"ok">>, #{}} end),
    {Worker, Store, Root, Previous, [ecai_knowledge | Mocks]}.

cleanup({Worker, Store, Root, Previous, Mocks}) ->
    gen_server:stop(Worker),
    gen_server:stop(Store),
    meck:unload(Mocks),
    case Previous of
        {ok, Value} -> application:set_env(ecai, conversation_history_dir, Value);
        undefined -> application:unset_env(ecai, conversation_history_dir)
    end,
    file:del_dir_r(Root).

send(Id, Body, Auth) ->
    {Module, Action} = case Id of
        single -> {ecai_chat_http_handler, chat};
        _ -> {ecai_conversation_http, conversation_message}
    end,
    Req = #{body => jsx:encode(Body), id => Id},
    {stop, {Status, Bytes}, _} = Module:from_json(Req, Auth#{action => Action}),
    {Status, jsx:decode(Bytes, [return_maps])}.

direct(Id, Message) ->
    ok = meck:reset(ecai_knowledge),
    ok = meck:reset(ecai_ollama_pool),
    {200, Response} = send(Id, #{message => Message, indexes => <<"none">>},
        #{owner => <<"alice">>}),
    ?assertEqual([], meck:history(ecai_knowledge)),
    Selection = #{<<"mode">> => <<"none">>, <<"indexes">> => []},
    ?assertMatch(#{<<"selection">> := Selection, <<"reply">> := <<"ok">>,
        <<"retrieval">> := #{<<"selection">> := Selection, <<"count">> := 0,
            <<"backends">> := [], <<"partial">> := false, <<"compute">> :=
                #{<<"billing">> := #{<<"receipt_id">> := <<"paid">>}}}}, Response),
    [Messages] = [Ms || {_, {_, chat_messages, [chat, Ms, _]}, _} <- meck:history(ecai_ollama_pool)],
    Messages.

direct_single_turn() ->
    {Info, _, _} = ecai_chat_http_handler:to_json(#{}, #{action => chat}),
    ?assertMatch(#{<<"retrieval">> := #{<<"direct_chat">> := true}}, jsx:decode(Info, [return_maps])),
    %% Punctuation-only input has no valid lexical search plan.
    [#{<<"role">> := <<"system">>, <<"content">> := Policy},
     #{<<"role">> := <<"user">>, <<"content">> := <<"?!!">>}] = direct(single, <<"?!!">>),
    ?assertEqual(nomatch, binary:match(Policy, <<"sources">>)).

direct_thread() ->
    Owner = <<"alice">>,
    {ok, #{id := Project}} = ecai_conversation_store:create_project(Owner,
        <<"Writing">>, <<"Use short sentences">>),
    {ok, #{id := Id}} = ecai_conversation_store:create_conversation(Owner, Project, <<>>, <<"mentor">>),
    {ok, #{id := Other}} = ecai_conversation_store:create_conversation(Owner, Project, <<"Unrelated">>),
    {ok, _} = ecai_conversation_store:append_exchange(Owner, Other, <<"neptune private">>, <<"secret">>, #{}),
    {ok, _} = ecai_conversation_store:append_exchange(Owner, Id, <<"first">>, <<"second">>, #{}),
    {ok, #{related := [_ | _]}} = ecai_conversation_store:context(Owner, Id, <<"neptune">>, 12),
    {ok, #{related := []}} = ecai_conversation_store:context(Owner, Id, none, 12),
    [#{<<"role">> := <<"system">>, <<"content">> := Policy},
     #{<<"role">> := <<"user">>, <<"content">> := <<"first">>},
     #{<<"role">> := <<"assistant">>, <<"content">> := <<"second">>},
     #{<<"role">> := <<"user">>, <<"content">> := Latest}] = direct(Id, <<"neptune">>),
    ?assertNotEqual(nomatch, binary:match(Policy, <<"Tutor style">>)),
    ?assertEqual(nomatch, binary:match(Policy, <<"Use short sentences">>)),
    ?assertEqual(<<"Project preferences:\nUse short sentences\n\nneptune">>, Latest),
    {ok, #{messages := [_, _, _, #{meta := #{retrieval_selection := #{mode := none}}}]}} =
        ecai_conversation_store:get_conversation(Owner, Id).

personal_connector() ->
    ok = meck:reset(ecai_compute_meter),
    ok = meck:expect(damage_gun, post, fun("provider.invalid", 11434, "/api/chat", _, Raw, _) ->
        #{<<"model">> := <<"private">>, <<"messages">> := [
            #{<<"role">> := <<"system">>},
            #{<<"role">> := <<"user">>, <<"content">> := <<"hi">>}]} = jsx:decode(Raw, [return_maps]),
        {ok, #{status => 200, body => <<>>, json => #{<<"message">> => #{<<"content">> => <<"hello">>}}}}
    end),
    {200, Response} = send(single, #{message => <<"hi">>, indexes => <<"none">>,
        user_id => <<"alice">>}, #{owner => <<"bob">>}),
    ?assertMatch(#{<<"reply">> := <<"hello">>, <<"user_id">> := <<"bob">>,
        <<"retrieval">> := #{<<"compute">> := #{<<"billing">> :=
            #{<<"charged_units">> := 0, <<"payer">> := <<"provider_account">>}}}}, Response),
    ?assert(meck:called(ecai_account_compute, release, [lease])),
    ?assertEqual([], meck:history(ecai_compute_meter)).

rejected_requests() ->
    Auth = #{owner => <<"alice">>},
    {ok, #{id := Id}} = ecai_conversation_store:create_conversation(<<"alice">>, undefined, <<>>),
    Body = #{message => <<"hello">>, indexes => <<"none">>},
    ok = meck:reset(ecai_account_compute),
    lists:foreach(fun(Route) ->
        ?assertMatch({401, _}, send(Route, Body, #{})),
        lists:foreach(fun(Bad) ->
            ?assertMatch({400, #{<<"error">> := <<"invalid_index_selection">>}},
                send(Route, Body#{indexes := Bad}, Auth))
        end, [false, null, #{}, <<"off">>, <<"NONE">>, [<<"unknown-id">>]])
    end, [single, Id]),
    ?assertMatch({404, _}, send(Id, Body, #{owner => <<"bob">>})),
    ?assertEqual({error, authenticated_account_required},
        ecai_chat:get_reply(Id, <<"alice">>, <<"hi">>, #{indexes => none, compute_owner => <<"bob">>})),
    ?assertEqual({error, personality_not_owned}, ecai_chat:get_reply(Id, <<"alice">>, <<"hi">>,
        #{indexes => none, compute_owner => <<"alice">>, personality_ref => <<"denied">>})),
    ?assertEqual([], meck:history(ecai_account_compute)),
    {ok, #{messages := []}} = ecai_conversation_store:get_conversation(<<"alice">>, Id).

answer(Text) ->
    meck:expect(ecai_ollama_pool, generate_text, fun(chat, _, _) -> {ok, Text, #{}} end).

last_prompt() ->
    lists:last([P || {_, {_, generate_text, [chat, P, _]}, _} <- meck:history(ecai_ollama_pool)]).

with_setting(Key, Value, Fun) ->
    Old = application:get_env(ecai, Key),
    ok = application:set_env(ecai, Key, Value),
    try Fun() after
        case Old of
            undefined -> application:unset_env(ecai, Key);
            {ok, Original} -> application:set_env(ecai, Key, Original)
        end
    end.

new_chat(Owner, Project) ->
    {ok, #{id := Id}} = ecai_conversation_store:create_conversation(Owner, Project, <<>>),
    Id.

ordinary_chats() ->
    Auth = #{owner => <<"alice">>},
    ok = meck:reset(ecai_compute_meter),
    ok = meck:reset(ecai_ollama_pool),
    lists:foreach(fun(Route) ->
        lists:foreach(fun(Input) ->
            {200, #{<<"reply">> := <<"Generated reply">>,
                    <<"selection">> := #{<<"mode">> := <<"all">>},
                    <<"retrieval">> := #{<<"fallback">> := <<"model">>,
                        <<"learning">> := #{<<"count">> := 0},
                        <<"compute">> := #{<<"billing">> := #{<<"receipt_id">> := <<"paid">>}}}}}
                = send(Route, #{message => Input}, Auth),
            Prompt = last_prompt(),
            ?assertNotEqual(nomatch, binary:match(Prompt, Input)),
            ?assertEqual(nomatch, binary:match(Prompt, <<"Not in sources or history">>))
        end, [<<"Hello">>, <<"?!">>, <<"നമസ്കാരം"/utf8>>, binary:copy(<<"x">>, 1024)]),
        ?assertMatch({400, _}, send(Route, #{message => <<"   ">>}, Auth))
    end, [single, new_chat(<<"alice">>, undefined)]),
    ?assertEqual(8, meck:num_calls(ecai_compute_meter, run, 4)),
    ?assertEqual(8, meck:num_calls(ecai_ollama_pool, generate_text, 3)),
    ?assertEqual(0, meck:num_calls(ecai_ollama_pool, chat_messages, 3)).

saved_learning() ->
    %% Real point lookup and authorized model registry. No model is run to
    %% retrieve the card. Sensitive fields must never enter a prompt or JSON.
    {ok, Root} = application:get_env(ecai, conversation_history_dir),
    {ok, Learner} = ecai_learning_store:start_link(#{state_root => filename:join(Root, "cards")}),
    try
        Card = #{<<"system_purpose">> => <<"Example architecture fact">>,
                 <<"notes">> => <<"never-send">>, <<"inference">> => #{<<"key">> => <<"never-send">>}},
        ok = ecai_learning_store:put_global_knowledge(Card),
        Auth = #{owner => <<"alice">>}, Body = #{message => <<"How does ECAI work?">>},
        lists:foreach(fun(Route) ->
            {200, Result} = send(Route, Body, Auth),
            ?assertMatch(#{<<"retrieval">> := #{<<"learning">> :=
                #{<<"architecture_count">> := 1, <<"status">> := <<"ready">>}}}, Result),
            ?assertNot(maps:is_key(<<"fallback">>, maps:get(<<"retrieval">>, Result))),
            ?assertNotEqual(nomatch, binary:match(last_prompt(), <<"Example architecture fact">>)),
            ?assertEqual(nomatch, binary:match(last_prompt(), <<"never-send">>)),
            ?assertEqual(nomatch, binary:match(jsx:encode(Result), <<"Example architecture fact">>))
        end, [single, new_chat(<<"alice">>, undefined)]),
        {200, _} = send(single, #{message => <<"cake recipe">>}, Auth),
        ?assertEqual(nomatch, binary:match(last_prompt(), <<"Example architecture fact">>)),
        lists:foreach(fun({K, V}) ->
            with_setting(K, V, fun() ->
                {200, _} = send(single, Body, Auth),
                ?assertEqual(nomatch, binary:match(last_prompt(), <<"Example architecture fact">>))
            end)
        end, [{chat_learning_enabled, false}, {ollama_api_enabled, false},
              {ollama_api_code_index_dir, "explicit-code-index"}]),
        Native = #{<<"messages">> => [#{<<"role">> => <<"user">>, <<"content">> => <<"ECAI">>}]},
        {ok, Prepared, #{source_count := 1}} = ecai_ollama_http:prepare_request(
            chat, Native, #{backend_model => <<"M">>, profile => rag}, <<"alice">>),
        ?assertNotEqual(nomatch, binary:match(jsx:encode(Prepared), <<"Example architecture fact">>)),
        ?assertEqual(nomatch, binary:match(jsx:encode(Prepared), <<"never-send">>)),
        ok = sys:suspend(Learner),
        try with_setting(chat_learning_timeout_ms, 20, fun() ->
            ?assertMatch({200, #{<<"retrieval">> := #{<<"learning">> := #{<<"status">> := <<"timeout">>}}}},
                send(single, Body, Auth))
        end) after sys:resume(Learner) end
    after gen_server:stop(Learner) end.

private_recall() ->
    Owner = <<"alice">>, Other = <<"bob">>, Auth = #{owner => Owner},
    {ok, #{id := Project}} = ecai_conversation_store:create_project(Owner, <<"Scope">>, <<>>),
    Old = new_chat(Owner, undefined), Current = new_chat(Owner, undefined),
    Archived = new_chat(Owner, undefined),
    Query = <<"starfruit policy">>,
    ok = answer(<<"Apply rule 41">>),
    {200, _} = send(Old, #{message => Query}, Auth),
    ok = answer(<<"Generated reply">>),
    lists:foreach(fun({Account, Id}) ->
        {ok, _} = ecai_conversation_store:append_exchange(Account, Id, Query, <<"private-other">>, #{})
    end, [{Other, new_chat(Other, undefined)}, {Owner, new_chat(Owner, Project)}, {Owner, Archived}]),
    {ok, _} = ecai_conversation_store:update_conversation(Owner, Archived, #{archived => true}),
    {200, Result} = send(Current, #{message => Query}, Auth),
    ?assertMatch(#{<<"history_saved">> := true, <<"assistant_message">> :=
        #{<<"meta">> := #{<<"learning">> := #{<<"history_count">> := 2, <<"count">> := 1}}}}, Result),
    ?assertNotEqual(nomatch, binary:match(last_prompt(), <<"Apply rule 41">>)),
    ?assertEqual(nomatch, binary:match(last_prompt(), Old)),
    ?assertEqual(nomatch, binary:match(last_prompt(), <<"private-other">>)),
    with_setting(chat_learning_enabled, false, fun() ->
        {200, _} = send(new_chat(Owner, undefined), #{message => Query}, Auth),
        ?assertEqual(nomatch, binary:match(last_prompt(), <<"Apply rule 41">>))
    end),
    {200, _} = send(new_chat(Owner, undefined), #{message => Query, indexes => []}, Auth),
    ?assertEqual(nomatch, binary:match(last_prompt(), <<"Apply rule 41">>)),
    {ok, _} = ecai_conversation_store:delete_conversation(Owner, Old),
    {200, _} = send(Current, #{message => Query}, Auth),
    ?assertEqual(nomatch, binary:match(last_prompt(), <<"Apply rule 41">>)).

interleaved_answers() ->
    O = <<"alice">>, C = new_chat(O, undefined), Other = new_chat(O, undefined),
    Append = fun(Role, Text, Meta) ->
        {ok, _} = ecai_conversation_store:append_message(O, C, Role, Text, Meta)
    end,
    Append(user, <<"wintergreen">>, #{}),
    Append(user, <<"summerhill">>, #{}),
    Append(assistant, <<"cobalt">>, #{reply_to_seq => 1}),
    Append(assistant, <<"saffron">>, #{reply_to_seq => 2}),
    lists:foreach(fun({Q, A}) ->
        lists:foreach(fun(Term) ->
            {ok, #{related := [#{content := Q}, #{content := A}]}} =
                ecai_conversation_store:context(O, Other, Term, 12)
        end, [Q, A])
    end, [{<<"wintergreen">>, <<"cobalt">>}, {<<"summerhill">>, <<"saffron">>}]),
    {ok, _} = ecai_conversation_store:delete_conversation(O, C),
    ?assertEqual([], dets:lookup(ecai_conversation_postings_dets, {O, {reply_to, C, 1}})).

strict_scopes() ->
    Auth = #{owner => <<"alice">>},
    {200, #{<<"retrieval">> := Meta}} = send(single,
        #{message => <<"hello">>, indexes => []}, Auth),
    ?assertMatch(#{<<"selection">> := #{<<"mode">> := <<"selected">>, <<"indexes">> := []}}, Meta),
    ?assertNot(maps:is_key(<<"learning">>, Meta)),
    ?assertNot(maps:is_key(<<"fallback">>, Meta)),
    ok = meck:reset(ecai_account_compute),
    ?assertMatch({400, _}, send(single, #{message => <<"hello">>, indexes => [<<"pool:other">>]}, Auth)),
    ?assertEqual([], meck:history(ecai_account_compute)).

slow_retrieval() ->
    ok = meck:expect(ecai_knowledge, context, fun(_, _, _, _) -> timer:sleep(2000) end),
    with_setting(chat_retrieval_timeout_ms, 20, fun() ->
        ?assertMatch({200, #{<<"retrieval">> := #{<<"reason">> := <<"timeout">>,
            <<"partial">> := true, <<"fallback">> := <<"model">>}}},
            send(single, #{message => <<"hello">>}, #{owner => <<"alice">>}))
    end),
    ok = meck:expect(ecai_knowledge, context, fun(<<"alice">>, _, _, #{indexes := all}) ->
        {ok, [#{retrieval_index => <<"shared">>, title => <<"published fact">>}],
             #{selection => #{mode => all, indexes => [<<"shared">>]}, count => 1}}
    end),
    {200, #{<<"retrieval">> := Meta}} = send(single, #{message => <<"hello">>}, #{owner => <<"alice">>}),
    ?assertNot(maps:is_key(<<"fallback">>, Meta)),
    ?assertNotEqual(nomatch, binary:match(last_prompt(), <<"published fact">>)).

empty_answers() ->
    Owner = <<"alice">>, Id = new_chat(Owner, undefined),
    ok = meck:reset(ecai_compute_meter),
    ok = answer(<<"  \n ">>),
    ok = meck:expect(ecai_ollama_pool, chat_messages, fun(chat, _, _) -> {ok, <<>>, #{}} end),
    lists:foreach(fun(Route) ->
        lists:foreach(fun(Body) ->
            ?assertMatch({502, #{<<"error">> := <<"compute_failed">>,
                <<"billing">> := #{<<"receipt_id">> := <<"paid">>}}},
                send(Route, Body#{message => <<"example">>}, #{owner => Owner}))
        end, [#{}, #{indexes => <<"none">>}])
    end, [single, Id]),
    ?assertEqual(4, meck:num_calls(ecai_compute_meter, run, 4)),
    {ok, #{messages := Messages}} = ecai_conversation_store:get_conversation(Owner, Id),
    ?assertEqual([<<"user">>, <<"user">>], [maps:get(role, M) || M <- Messages]),
    ok = answer(<<"Generated reply">>).

long_answers() ->
    Owner = <<"alice">>, Id = new_chat(Owner, undefined),
    Long = binary:copy(<<"A">>, 20000), TooLong = binary:copy(<<"B">>, 131073),
    ok = answer(Long),
    {200, #{<<"reply">> := Long, <<"history_saved">> := true}} =
        send(Id, #{message => <<"first">>}, #{owner => Owner}),
    ok = answer(TooLong),
    {200, #{<<"reply">> := TooLong, <<"history_saved">> := false}} =
        send(Id, #{message => <<"second">>}, #{owner => Owner}),
    {ok, #{messages := [_, #{content := Long}, #{role := <<"user">>}]}} =
        ecai_conversation_store:get_conversation(Owner, Id),
    ok = answer(<<"Generated reply">>).

parallel_workers() ->
    {ok, Second} = ecai_chat:start_link([]),
    ok = gen_server:stop(Second).

indexed_requests() ->
    %% An explicit list remains strict. An unavailable default registry permits
    %% one metered answer, labelled as model-only and still scoped to "all".
    ok = meck:expect(ecai_knowledge, context, fun(_, _, _, _) -> {error, knowledge_unavailable} end),
    ok = meck:reset(ecai_account_compute),
    ok = meck:reset(ecai_ollama_pool),
    {ok, #{id := Id}} = ecai_conversation_store:create_conversation(<<"alice">>, undefined, <<>>),
    lists:foreach(fun(Route) ->
        lists:foreach(fun(Extra) ->
            ?assertMatch({503, #{<<"error">> := <<"knowledge_unavailable">>}},
                send(Route, Extra#{message => <<"hello">>}, #{owner => <<"alice">>}))
        end, [#{indexes => []}, #{indexes => [<<"shared">>]}])
    end, [single, Id]),
    ?assertEqual([], meck:history(ecai_account_compute)),
    lists:foreach(fun(Route) ->
        lists:foreach(fun(Extra) ->
            ?assertMatch({200, #{<<"retrieval">> := #{<<"fallback">> := <<"model">>,
                <<"partial">> := true, <<"selection">> := #{<<"mode">> := <<"all">>}}}},
                send(Route, Extra#{message => <<"thunderbird">>}, #{owner => <<"alice">>}))
        end, [#{}, #{indexes => <<"all">>}])
    end, [single, Id]),
    ?assertEqual(4, meck:num_calls(ecai_ollama_pool, generate_text, 3)),
    ?assertEqual(0, meck:num_calls(ecai_ollama_pool, chat_messages, 3)).

payment_failure() ->
    ok = meck:reset(ecai_ollama_pool),
    ok = meck:expect(ecai_compute_meter, run, fun(_, _, _, _) -> {error, insufficient_damage} end),
    {ok, #{id := Id}} = ecai_conversation_store:create_conversation(<<"alice">>, undefined, <<>>),
    lists:foreach(fun(Route) ->
        ?assertMatch({402, #{<<"error">> := <<"insufficient_damage">>}},
            send(Route, #{message => <<"hello">>, indexes => <<"none">>}, #{owner => <<"alice">>}))
    end, [single, Id]),
    ?assertEqual(0, meck:num_calls(ecai_ollama_pool, chat_messages, 3)).
