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
    Mocks = [cowboy_req, damage_auth, damage_gun, poolboy, ecai_personalities,
             ecai_account_compute, ecai_compute_meter, ecai_ollama_pool],
    ok = meck:new(Mocks, [non_strict]),
    ok = meck:new(ecai_knowledge, [passthrough]),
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
    ok = meck:expect(ecai_ollama_pool, status, fun() -> #{nodes => [#{roles => [chat]}]} end),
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

indexed_requests() ->
    %% Selected indexes and the default must never silently become direct chat.
    ok = meck:expect(ecai_knowledge, context, fun(_, _, _, _) -> {error, knowledge_unavailable} end),
    ok = meck:reset(ecai_account_compute),
    {ok, #{id := Id}} = ecai_conversation_store:create_conversation(<<"alice">>, undefined, <<>>),
    lists:foreach(fun(Route) ->
        lists:foreach(fun(Extra) ->
            ?assertMatch({503, #{<<"error">> := <<"knowledge_unavailable">>}},
                send(Route, Extra#{message => <<"hello">>}, #{owner => <<"alice">>}))
        end, [#{}, #{indexes => <<"all">>}, #{indexes => []}, #{indexes => [<<"shared">>]}])
    end, [single, Id]),
    ?assertEqual([], meck:history(ecai_account_compute)).

payment_failure() ->
    ok = meck:reset(ecai_ollama_pool),
    ok = meck:expect(ecai_compute_meter, run, fun(_, _, _, _) -> {error, insufficient_damage} end),
    {ok, #{id := Id}} = ecai_conversation_store:create_conversation(<<"alice">>, undefined, <<>>),
    lists:foreach(fun(Route) ->
        ?assertMatch({402, #{<<"error">> := <<"insufficient_damage">>}},
            send(Route, #{message => <<"hello">>, indexes => <<"none">>}, #{owner => <<"alice">>}))
    end, [single, Id]),
    ?assertEqual(0, meck:num_calls(ecai_ollama_pool, chat_messages, 3)).
