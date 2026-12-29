-module(erm_chat_ui_tests).
-export([init/1]).
-include_lib("eunit/include/eunit.hrl").
-define(TOKEN, <<"erm-chat-ui-private-test-token">>).

missing_token_opens_native_login_and_fetches_bearer_test_() -> {timeout, 15, fun() -> with_backend(2, fun() ->
    {ok, _} = erm_chat:start(maps:put(token, <<>>, options())),
    await_status(fun(#{login_modal := Open, credentials_configured := C}) -> Open andalso not C end),
    ?assertMatch(#{modal := true, transient_for_class := <<"erm_chat">>},
                 maps:with([modal, transient_for_class], props(named(erm_chat_login_window)))),
    ?assertEqual(<<"erm-chat erm_chat">>, prop(erm_chat_window, class)),
    type_text(erm_chat_login_email, <<"user@example.com">>),
    type_text(erm_chat_login_password, <<"private-login-password">>),
    key(erm_chat_login_password, 'Return', <<>>),
    Login = api_call(login),
    ?assertEqual([<<"user@example.com">>, <<"private-login-password">>], args(Login)),
    ?assertEqual(<<>>, text(erm_chat_login_password)),
    ?assertEqual(true, maps:get(login_modal, erm_chat:status())),
    answer(Login, {ok, #{<<"access_token">> => ?TOKEN}}),
    answer(api_call(list), list_reply()),
    answer(api_call(personalities), {ok, #{<<"items">> => []}}),
    answer(api_call(projects), {ok, #{<<"projects">> => []}}),
    await_idle(),
    ?assertMatch(#{credentials_configured := true, login_modal := false}, erm_chat:status()),
    ?assertEqual(<<>>, text(erm_chat_login_password)),
    ?assertEqual(nomatch, binary:match(term_to_binary(objects()), ?TOKEN))
end) end}.

login_failure_and_cancel_clear_secret_test_() -> {timeout, 15, fun() -> with_backend(2, fun() ->
    {ok, _} = erm_chat:start(maps:put(token, <<>>, options())),
    await_status(fun(#{login_modal := V}) -> V end),
    type_text(erm_chat_login_email, <<"user@example.com">>),
    type_text(erm_chat_login_password, <<"bad-password">>),
    key(erm_chat_login_password, 'Return', <<>>),
    Login = api_call(login),
    answer(Login, {error, #{kind => unauthorized, status => 401,
                            message => <<"Incorrect credentials">>}}),
    await_idle(),
    ?assertMatch(#{login_modal := true, credentials_configured := false}, erm_chat:status()),
    ?assertEqual(<<>>, text(erm_chat_login_password)),
    type_text(erm_chat_login_password, <<"retry-password">>),
    key(erm_chat_login_password, 'Return', <<>>),
    Pending = api_call(login), WorkerMonitor = monitor(process, worker(Pending)),
    click_label(<<"Cancel">>), await_down(WorkerMonitor),
    await_status(fun(#{login_modal := Open, requests := N}) -> not Open andalso N =:= 0 end),
    ?assertEqual(<<>>, text(erm_chat_login_password))
end) end}.

expired_token_clears_account_and_preserves_unsent_prompt_test_() -> {timeout, 15, fun() -> with_ui(fun() ->
    open_loaded(<<"a">>, []),
    {ok, _} = erm_chat:send(<<"write safely">>),
    Send = api_call(send),
    answer(Send, {error, #{status => 401, kind => unauthorized,
                           uncertain => false, message => <<"Session expired">>}}),
    await_status(fun(#{login_modal := Modal, credentials_configured := C, requests := N}) ->
        Modal andalso not C andalso N =:= 0 end),
    ?assertEqual(<<"write safely">>, text(erm_chat_composer)),
    ?assertEqual(<<>>, text(erm_chat_login_password)),
    ?assertEqual(1, maps:get(conversations, erm_chat:status()))
end) end}.

native_structure_and_actions_test_() -> {timeout, 15, fun() -> with_ui(fun() ->
    Objects = objects(),
    [Window] = [I || {I, #{type := window}} <- maps:to_list(Objects)],
    ?assertMatch([#{type := box}], [O || #{parent := P} = O <- maps:values(Objects), P =:= Window]),
    ?assertMatch({ok, #{<<"erm_chat">> := _}}, gtknode4:call(test_stylesheets)),
    ok = erm_chat:hide(),
    ?assertMatch(#{visible := false}, erm_chat:status()),
    ok = erm_chat:show(),
    ?assertMatch(#{visible := true}, erm_chat:status()),
    click_label(<<"Explain a concept">>),
    await(fun() -> text(erm_chat_composer) =:= <<"Explain this concept clearly, with an example: ">> end),
    key(erm_chat_composer, 'Return', <<"Hello ECAI">>),
    Create = api_call(create),
    ?assertMatch([#{<<"personality_ref">> := <<"default">>}], args(Create)),
    answer(Create, {ok, #{<<"conversation">> => conversation(<<"created">>, <<"New session">>)}}),
    Send = api_call(send),
    ?assertEqual([<<"created">>, <<"Hello ECAI">>], args(Send)),
    ReplyText = <<"**Hello**\n\n~~~erlang\nok.\n~~~\n">>,
    answer(Send, reply(<<"created">>, <<"Hello ECAI">>, ReplyText)),
    await_status(fun(#{active := A, pending := P, message_count := N}) -> A =:= <<"created">> andalso P =:= 0 andalso N =:= 2 end),
    ?assert(lists:member(<<"<b>Hello</b>">>, markup_values())),
    click_label(<<"Copy code">>),
    await(fun() -> prop(erm_chat_window, clipboard_text) =:= <<"ok.\n">> end),
    click_label(<<"Copy text">>),
    await(fun() -> prop(erm_chat_window, clipboard_text) =:= <<"Hello\nok.\n">> end),
    click_label(<<"Copy Markdown">>),
    await(fun() -> prop(erm_chat_window, clipboard_text) =:= ReplyText end),
    key(erm_chat_window, new_chat, <<>>),
    await_status(fun(#{active := A, message_count := N}) -> A =:= new_chat andalso N =:= 0 end)
end) end}.

%% Exercise the same dynamic child path used by the desktop supervisor.
init(chat_test) -> {ok, {#{strategy => one_for_one}, []}}.

supervised_windows_have_independent_lifetimes_test_() -> {timeout, 15, fun() ->
    with_backend(2, fun() ->
        {ok, Sup} = supervisor:start_link({local, erm_sup}, ?MODULE, chat_test),
        unlink(Sup),
        try
            {ok, Primary} = erm_chat:start(options()), answer_bootstrap(),
            {ok, Primary} = erm_chat:start(options()),
            {ok, Extra} = erm_chat:start((options())#{new_window => true, indexes => none}),
            answer_bootstrap(),
            {ok, Third} = erm_chat:new_window(), answer_bootstrap(),
            ?assertMatch(#{mode := direct}, erm_chat:status(Extra)),
            ?assertMatch(#{mode := indexed}, erm_chat:status(Third)),
            ?assertEqual(3, length(supervisor:which_children(Sup))),
            ok = erm_chat:stop(Extra),
            await(fun() -> length(supervisor:which_children(Sup)) =:= 2 end),
            ?assert(is_process_alive(Third)),
            ?assertEqual(Primary, whereis(erm_chat))
        after gen_server:stop(Sup) end
    end)
end}.

window_isolation_and_close_test_() -> {timeout, 15, fun() -> with_ui(fun() ->
    Primary = whereis(erm_chat),
    ?assertEqual({error, unsaved_conversation}, erm_chat:open_in_new_window()),
    type_text(erm_chat_composer, <<"private unsent draft">>),
    Main = named(erm_chat_window),
    {ok, Secondary} = erm_chat:new_window(),
    answer_bootstrap(),
    await(fun() -> maps:get(requests, erm_chat:status(Secondary)) =:= 0 end),
    ?assertEqual(Primary, whereis(erm_chat)),
    ?assertMatch(#{active := new_chat, credentials_configured := true}, erm_chat:status(Secondary)),
    [Other] = [I || {I, #{type := window}} <- maps:to_list(objects()), I =/= Main],
    ?assertNotEqual(maps:get(class, props(Main)), maps:get(class, props(Other))),
    ?assertEqual(1, length([T || T <- text_values(), T =:= <<"private unsent draft">>])),
    ok = erm_chat:open(Secondary, <<"b">>),
    answer(api_call(get), history(<<"b">>, [])),
    await(fun() -> maps:get(requests, erm_chat:status(Secondary)) =:= 0 end),
    {ok, _} = erm_chat:send(Secondary, <<"pending in second window">>),
    Request = api_call(send),
    ?assertMatch(#{active := new_chat, pending := 0}, erm_chat:status()),
    M = monitor(process, Secondary), W = monitor(process, worker(Request)),
    ok = gtknode4:call({inject, Other, hidden, #{}}),
    await_down(M), await_down(W),
    ?assertEqual(<<"private unsent draft">>, text(erm_chat_composer)),
    {ok, Sheets} = gtknode4:call(test_stylesheets),
    ?assertEqual([<<"erm_chat">>], maps:keys(Sheets))
end) end}.

support_opens_locally_and_defers_sign_in_test_() -> {timeout, 15, fun() ->
    with_backend(2, fun() ->
        application:set_env(erm, chat, (options())#{token => <<>>}),
        with_support(fun(Pid) ->
            ?assertEqual(undefined, whereis(erm_chat)),
            ?assertMatch(#{login_modal := false, credentials_configured := false}, erm_chat:status(Pid)),
            ?assertEqual({error, auth_required}, erm_chat:send(Pid, <<"How do I start?">>)),
            ?assertMatch(#{login_modal := true, requests := 0}, erm_chat:status(Pid)),
            ?assertEqual(<<"How do I start?">>, text(erm_chat_composer)),
            type_text(erm_chat_login_email, <<"user@example.com">>),
            type_text(erm_chat_login_password, <<"fixture password">>),
            key(erm_chat_login_password, 'Return', <<>>),
            answer(api_call(login), {ok, #{<<"access_token">> => ?TOKEN}}),
            await_support(fun() -> maps:get(credentials_configured, erm_chat:status(Pid)) end),
            ?assertEqual(<<"How do I start?">>, text(erm_chat_composer)),
            ?assertEqual(nomatch, binary:match(term_to_binary(objects()), ?TOKEN))
        end)
    end)
end}.

support_status_is_reviewable_and_history_reconciles_test_() -> {timeout, 15, fun() ->
    with_backend(2, fun() ->
        application:set_env(erm, chat, options()),
        with_support(fun(Pid) ->
            Question = <<"Why am I waiting?">>, Id = <<"support">>,
            type_text(erm_chat_composer, Question),
            Pid ! {support_context, self(), #{stage => <<"Review">>, next => <<"Review diff">>,
                                             learning => <<"Learner 3 of 8">>}},
            ?assertMatch(#{requests := 0}, erm_chat:status(Pid)),
            ?assertEqual(Question, text(erm_chat_composer)),
            click_label(<<"Add status">>),
            await_support(fun() -> binary:match(text(erm_chat_composer), <<"Learner 3 of 8">>) =/= nomatch end),
            Draft = text(erm_chat_composer),
            ?assertNotEqual(nomatch, binary:match(Draft, Question)),
            ?assertNotEqual(nomatch, binary:match(Draft, <<"Review diff">>)),
            ?assertMatch(#{requests := 0, active := new_chat}, erm_chat:status(Pid)),
            key(erm_chat_composer, 'Return', Draft),
            Create = api_call(create),
            ?assertMatch([#{<<"title">> := <<"Workbench support">>,
                            <<"personality_ref">> := <<"default">>, <<"project_id">> := null}], args(Create)),
            answer(Create, {ok, #{<<"conversation">> => conversation(Id, <<"Workbench support">>)}}),
            First = api_call(send_direct), [Id, Wire] = args(First),
            ?assertNotEqual(nomatch, binary:match(Wire, <<"Workbench">>)),
            ?assertNotEqual(nomatch, binary:match(Wire, Draft)),
            answer(First, reply(Id, Wire, <<"Check learning">>)),
            await_support(fun() -> maps:get(pending, erm_chat:status(Pid)) =:= 0 end),
            ?assertMatch(#{message_count := 2, requests := 0}, erm_chat:status(Pid)),
            ?assert(lists:member(Draft, text_values())),
            ?assertNot(lists:member(Wire, text_values())),
            Followup = <<"What comes next?">>,
            {ok, _} = erm_chat:send(Pid, Followup),
            Next = api_call(send_direct), [Id, Wire2] = args(Next),
            ?assertNotEqual(nomatch, binary:match(Wire2, <<"Workbench">>)),
            ?assertNotEqual(nomatch, binary:match(Wire2, Followup)),
            ?assertEqual(nomatch, binary:match(Wire2, <<"Learner 3 of 8">>)),
            answer(Next, {error, #{uncertain => false, message => <<"Rejected">>}}),
            await_support(fun() -> text(erm_chat_composer) =:= Followup end),
            key(erm_chat_composer, 'Return', Followup),
            Retry = api_call(send_direct), ?assertEqual([Id, Wire2], args(Retry)),
            answer(Retry, {error, #{uncertain => true, message => <<"Timeout">>}}),
            Get = api_call(get), ?assertEqual([Id], args(Get)),
            ?assertEqual({error, pending_request}, erm_chat:send(Pid, Followup)),
            answer(Get, history(Id, messages(Id, Wire, <<"Check learning">>) ++ [
                message(Id, 3, <<"user">>, Wire2), message(Id, 4, <<"assistant">>, <<"Refresh">>)])),
            await_support(fun() -> maps:get(pending, erm_chat:status(Pid)) =:= 0 end),
            ?assertMatch(#{message_count := 4}, erm_chat:status(Pid)),
            ?assert(lists:member(Followup, text_values()))
        end)
    end)
end}.

support_uses_selected_indexes_and_personality_test_() -> {timeout, 15, fun() ->
    with_backend(2, fun() ->
        application:set_env(erm, chat, options()),
        Indexes = [<<"erm-docs">>],
        Ref = <<"purchase:", (binary:copy(<<"a">>, 64))/binary>>,
        PrevIndexes = application:get_env(erm, workbench_support_indexes),
        PrevPersona = application:get_env(erm, workbench_support_personality),
        try
            application:set_env(erm, workbench_support_indexes, Indexes),
            application:set_env(erm, workbench_support_personality, Ref),
            with_support(fun(Pid) ->
                ?assertEqual({error, invalid_message}, erm_chat:send(Pid, binary:copy(<<"x">>, 16384))),
                ?assertMatch(#{requests := 0}, erm_chat:status(Pid)),
                click_label(<<"Indexed">>),
                await_support(fun() -> maps:get(mode, erm_chat:status(Pid)) =:= indexed end),
                Q = <<"Where can I read about the verifier?">>,
                {ok, _} = erm_chat:send(Pid, Q),
                Create = api_call(create),
                ?assertMatch([#{<<"personality_ref">> := Ref}], args(Create)),
                Id = <<"docs">>,
                C = (conversation(Id, <<"Workbench support">>))#{<<"personality_ref">> := Ref},
                answer(Create, {ok, #{<<"conversation">> => C}}),
                Send = api_call(send_selected),
                [Indexes, Id, Wire] = args(Send),
                ?assertMatch({0, _}, binary:match(Wire, Q)),
                {ok, Reply} = reply(Id, Wire, <<"~~~sh\npwd\n~~~\n">>),
                answer(Send, {ok, Reply#{<<"conversation">> := C}}),
                await_support(fun() -> maps:get(pending, erm_chat:status(Pid)) =:= 0 end),
                ?assertEqual([], [P || #{type := button, props := P} <- maps:values(objects()),
                    maps:get(label, P, undefined) =:= <<"Review in terminal…"/utf8>>]),
                click_label(<<"New chat">>),
                await_support(fun() -> maps:get(active, erm_chat:status(Pid)) =:= new_chat end),
                ?assertMatch(#{message_count := 0, conversations := 1}, erm_chat:status(Pid))
            end)
        after
            restore_env(workbench_support_indexes, PrevIndexes),
            restore_env(workbench_support_personality, PrevPersona)
        end
    end)
end}.

support_inherits_sign_in_without_changing_primary_test_() -> {timeout, 15, fun() ->
    with_ui(fun() ->
        Primary = whereis(erm_chat),
        application:set_env(erm, chat, (options())#{token => <<>>}),
        type_text(erm_chat_composer, <<"private primary draft">>),
        with_support(fun(Pid) ->
            ?assertNotEqual(Primary, Pid),
            ?assertMatch(#{credentials_configured := true, mode := direct}, erm_chat:status(Pid)),
            {ok, _} = erm_chat:send(Pid, <<"How do I verify?">>),
            Create = api_call(create), Mon = monitor(process, worker(Create)),
            ok = gen_server:call(Pid, stop_waiting), await_down(Mon),
            ?assert(lists:member(<<"How do I verify?">>, text_values())),
            ?assertMatch(#{pending := 0, active := new_chat}, erm_chat:status(Primary))
        end),
        ?assertEqual(Primary, whereis(erm_chat)),
        ?assertEqual(<<"private primary draft">>, text(erm_chat_composer))
    end)
end}.

with_support(Fun) ->
    {ok, Pid} = erm_chat:open_support(self()),
    try
        ?assertMatch(#{requests := 0, login_modal := false}, erm_chat:status(Pid)),
        Fun(Pid),
        ?assertMatch(#{requests := 0, pending := 0}, erm_chat:status(Pid)),
        receive {chat_api_call, Unexpected, _, _, _} -> error({unexpected_support_call, Unexpected})
        after 0 -> ok end
    after erm_chat:stop(Pid) end.

%% The regular chat waiter drains background sidebar requests. In support,
%% even fetching the account's conversation list would be a regression.
await_support(Pred) -> await_support(Pred, 400).
await_support(_, 0) -> error(support_timeout);
await_support(Pred, Left) ->
    case Pred() of
        true -> ok;
        false ->
            receive {chat_api_call, Kind, _, _, _} -> error({unexpected_support_call, Kind})
            after 5 -> await_support(Pred, Left - 1) end
    end.

popout_fetches_history_without_replaying_messages_test_() -> {timeout, 15, fun() -> with_ui(fun() ->
    Messages = messages(<<"a">>, <<"old question">>, <<"old answer">>),
    open_loaded(<<"a">>, Messages),
    click_label(<<"Direct">>),
    await_status(fun(#{mode := Mode}) -> Mode =:= direct end),
    type_text(erm_chat_composer, <<"draft">>),
    {ok, Pid} = erm_chat:open_in_new_window(),
    answer_bootstrap(),
    Get = api_call(get), ?assertEqual([<<"a">>], args(Get)),
    answer(Get, history(<<"a">>, Messages)),
    await(fun() -> maps:get(requests, erm_chat:status(Pid)) =:= 0 end),
    ?assertMatch(#{active := <<"a">>, mode := direct, message_count := 2}, erm_chat:status(Pid)),
    ?assertEqual(none, unexpected_call(send_direct)),
    ?assertEqual(none, unexpected_call(send)),
    ok = erm_chat:stop(),
    ?assertEqual(<<>>, text(erm_chat_composer)),
    ?assert(lists:member(<<"old answer">>, markup_values())),
    {ok, Sheets} = gtknode4:call(test_stylesheets), ?assertEqual(1, maps:size(Sheets)),
    ok = erm_chat:stop(Pid),
    ?assertEqual(#{}, objects())
end) end}.

mode_is_captured_at_submit_and_keeps_selected_indexes_test_() -> {timeout, 15, fun() ->
    with_backend(2, fun() ->
        {ok, _} = erm_chat:start((options())#{indexes => [<<"docs">>]}),
        answer_bootstrap(), await_idle(),
        click_label(<<"Direct">>),
        await_status(fun(#{mode := Mode}) -> Mode =:= direct end),
        {ok, _} = erm_chat:send(<<"first">>),
        Create = api_call(create),
        click_label(<<"Indexed">>),
        await_status(fun(#{mode := Mode}) -> Mode =:= indexed end),
        answer(Create, {ok, #{<<"conversation">> => conversation(<<"a">>, <<>>)}}),
        Send = api_call(send_direct), ?assertEqual([<<"a">>, <<"first">>], args(Send)),
        answer(Send, reply(<<"a">>, <<"first">>, <<"answer">>)),
        answer(api_call(list), list_reply()), await_idle(),
        {ok, _} = erm_chat:send(<<"next">>),
        Selected = api_call(send_selected),
        ?assertEqual([[<<"docs">>], <<"a">>, <<"next">>], args(Selected)),
        answer(Selected, {error, #{uncertain => false, message => <<"Try Direct">>}}),
        await_idle(),
        ?assertEqual(<<"next">>, text(erm_chat_composer)),
        ?assertEqual(none, unexpected_call(send_direct))
    end)
end}.

review_offered_only_for_complete_assistant_commands_test_() -> {timeout, 15, fun() -> with_ui(fun() ->
    Code = <<"~~~bash\npwd\n~~~\n">>,
    open_loaded(<<"a">>, [message(<<"a">>, 1, <<"user">>, Code),
                         message(<<"a">>, 2, <<"system">>, Code),
                         message(<<"a">>, 3, <<"assistant">>, <<"~~~sh\nwhoami">>),
                         message(<<"a">>, 4, <<"assistant">>, <<"~~~python\nprint(1)\n~~~">>),
                         message(<<"a">>, 5, <<"assistant">>, Code)]),
    ?assertEqual(1, length([P || #{type := button, props := P} <- maps:values(objects()),
                          maps:get(label, P, undefined) =:= <<"Review in terminal…"/utf8>>]))
end) end}.

switching_during_send_keeps_reply_in_origin_test_() -> {timeout, 15, fun() -> with_ui(fun() ->
    open_loaded(<<"a">>, []),
    {ok, _} = erm_chat:send(<<"question A">>),
    SendA = api_call(send),
    click_label(<<"Beta">>),
    GetB = api_call(get),
    ?assertEqual([<<"b">>], args(GetB)),
    BMessages = messages(<<"b">>, <<"question B">>, <<"answer B">>),
    answer(GetB, history(<<"b">>, BMessages)),
    await_status(fun(#{active := A, message_count := N}) -> A =:= <<"b">> andalso N =:= 2 end),
    answer(SendA, reply(<<"a">>, <<"question A">>, <<"answer A">>)),
    await_status(fun(#{pending := P, requests := R}) -> P =:= 0 andalso R =:= 0 end),
    ?assertMatch(#{active := <<"b">>, message_count := 2}, erm_chat:status()),
    ?assert(lists:member(<<"answer B">>, markup_values())),
    ?assertNot(lists:member(<<"answer A">>, markup_values())),
    click_label(<<"Alpha">>),
    GetA = api_call(get),
    answer(GetA, history(<<"a">>, messages(<<"a">>, <<"question A">>, <<"answer A">>))),
    await_status(fun(#{active := A, requests := R}) -> A =:= <<"a">> andalso R =:= 0 end),
    ?assert(lists:member(<<"answer A">>, markup_values()))
end) end}.

drafts_survive_switch_and_late_history_test_() -> {timeout, 15, fun() -> with_ui(fun() ->
    open_loaded(<<"a">>, []),
    type_text(erm_chat_composer, <<"unfinished A">>),
    click_label(<<"Beta">>),
    GetB = api_call(get),
    type_text(erm_chat_composer, <<"typed while B loads">>),
    answer(GetB, history(<<"b">>, [])),
    await_idle(),
    ?assertEqual(<<"typed while B loads">>, text(erm_chat_composer)),
    click_label(<<"Alpha">>),
    GetA = api_call(get),
    answer(GetA, history(<<"a">>, [])),
    await_idle(),
    ?assertEqual(<<"unfinished A">>, text(erm_chat_composer)),
    ok = erm_chat:refresh(),
    RefreshList = api_call(list), RefreshGet = api_call(get),
    type_text(erm_chat_composer, <<"edited during refresh">>),
    answer(RefreshList, list_reply()), answer(RefreshGet, history(<<"a">>, [])),
    await_idle(),
    ?assertEqual(<<"edited during refresh">>, text(erm_chat_composer))
end) end}.

stale_history_cannot_erase_completed_send_test_() -> {timeout, 15, fun() -> with_ui(fun() ->
    open_loaded(<<"a">>, []),
    ok = erm_chat:refresh(),
    List = api_call(list), GetOld = api_call(get),
    answer(List, list_reply()),
    {ok, _} = erm_chat:send(<<"new question">>),
    Send = api_call(send),
    answer(Send, reply(<<"a">>, <<"new question">>, <<"new reply">>)),
    await_status(fun(#{message_count := N, pending := P}) -> N =:= 2 andalso P =:= 0 end),
    answer(GetOld, history(<<"a">>, [])),
    await_idle(),
    ?assertMatch(#{message_count := 2, pending := 0}, erm_chat:status()),
    ?assert(lists:member(<<"new reply">>, markup_values()))
end) end}.

stop_waiting_rejects_late_result_and_reconciles_test_() -> {timeout, 15, fun() -> with_ui(fun() ->
    open_loaded(<<"a">>, []),
    {ok, RequestRef} = erm_chat:send(<<"question">>),
    Send = api_call(send), WorkerMonitor = monitor(process, worker(Send)),
    ok = erm_chat:stop_waiting(), await_down(WorkerMonitor),
    Recovery = api_call(get),
    answer(Recovery, history(<<"a">>, [])), await_idle(),
    whereis(erm_chat) ! {chat_result, RequestRef, reply(<<"a">>, <<"question">>, <<"late answer">>)},
    ?assertMatch(#{pending := 1, message_count := 0}, erm_chat:status()),
    ?assertEqual({error, pending_request}, erm_chat:send(<<"do not duplicate">>)),
    ok = erm_chat:refresh(),
    List = api_call(list), Get = api_call(get),
    answer(List, list_reply()),
    answer(Get, history(<<"a">>, messages(<<"a">>, <<"question">>, <<"saved answer">>))),
    await_status(fun(#{pending := P, message_count := N, requests := R}) -> P =:= 0 andalso N =:= 2 andalso R =:= 0 end),
    ?assert(lists:member(<<"saved answer">>, markup_values()))
end) end}.

stopping_create_restores_unsent_draft_test_() -> {timeout, 15, fun() -> with_ui(fun() ->
    {ok, _} = erm_chat:send(<<"not sent yet">>),
    Create = api_call(create), Monitor = monitor(process, worker(Create)),
    ok = erm_chat:stop_waiting(), await_down(Monitor),
    %% Creation may have reached ECAI; no message POST has been issued.
    drain_optional_list(),
    await_status(fun(#{pending := P}) -> P =:= 0 end),
    ?assertEqual(<<"not sent yet">>, text(erm_chat_composer)),
    ?assertEqual(none, unexpected_call(send))
end) end}.

default_chat_shows_learning_and_model_fallback_test_() -> {timeout, 15, fun() -> with_ui(fun() ->
    Id = <<"a">>,
    open_loaded(Id, []),
    {ok, _} = erm_chat:send(<<"question">>),
    Send = api_call(send),
    {ok, P} = reply(Id, <<"question">>, <<"grounded answer">>),
    U = maps:get(<<"user_message">>, P),
    A = (maps:get(<<"assistant_message">>, P))#{<<"meta">> =>
        #{<<"learning">> => #{<<"count">> => 1}}},
    answer(Send, {ok, P#{<<"assistant_message">> := A}}),
    await_idle(),
    ?assert(lists:member(<<"ECAI · Learning"/utf8>>, text_values())),
    ?assert(lists:member(<<"grounded answer">>, markup_values())),
    B = (message(Id, 4, <<"assistant">>, <<"plain answer">>))#{<<"meta">> =>
        #{<<"fallback">> => <<"model">>, <<"learning">> => #{<<"count">> => 0}}},
    open_loaded(Id, [U, A, message(Id, 3, <<"user">>, <<"hello">>), B]),
    ?assert(lists:member(<<"ECAI · Model fallback"/utf8>>, text_values())),
    ?assert(lists:member(<<"plain answer">>, markup_values())),
    ?assertEqual(none, unexpected_call(send_direct))
end) end}.

unsaved_reply_is_visible_and_copyable_across_refresh_test_() -> {timeout, 15, fun() -> with_ui(fun() ->
    Id = <<"a">>,
    open_loaded(Id, []),
    {ok, _} = erm_chat:send(<<"question">>),
    Send = api_call(send),
    {ok, P} = reply(Id, <<"question">>, <<"retained locally">>),
    U = maps:get(<<"user_message">>, P),
    Local = (maps:remove(<<"assistant_message">>, P))#{<<"history_saved">> => false,
        <<"retrieval">> => #{<<"selection">> => #{<<"mode">> => <<"all">>},
                             <<"fallback">> => <<"model">>}},
    answer(Send, {ok, Local}),
    await_idle(),
    ?assertMatch(#{message_count := 1, pending := 0}, erm_chat:status()),
    ?assert(lists:member(<<"retained locally">>, markup_values())),
    ?assert(lists:member(<<"ECAI · Model fallback"/utf8>>, text_values())),
    open_loaded(Id, [U]),
    ?assert(lists:member(<<"ECAI could not save this answer. Copy it before closing this window.">>, text_values())),
    click_label(<<"Copy Markdown">>),
    await(fun() -> prop(erm_chat_window, clipboard_text) =:= <<"retained locally">> end),
    %% A delayed append can finish after a timeout. Show the answer once.
    open_loaded(Id, [U, maps:get(<<"assistant_message">>, P)]),
    ?assertEqual(1, length([ok || <<"retained locally">> <- markup_values()])),
    ?assertNot(lists:member(<<"ECAI could not save this answer. Copy it before closing this window.">>, text_values())),
    ?assertEqual(none, unexpected_call(send)),
    ?assertEqual(none, unexpected_call(send_direct))
end) end}.

blank_reply_cannot_resolve_pending_request_test_() -> {timeout, 15, fun() -> with_ui(fun() ->
    Id = <<"a">>,
    open_loaded(Id, []),
    {ok, _} = erm_chat:send(<<"question">>),
    answer(api_call(send), reply(Id, <<"question">>, <<" \n\t ">>)),
    answer(api_call(get), history(Id, messages(Id, <<"question">>, <<"  ">>))),
    await_idle(),
    ?assertMatch(#{pending := 1}, erm_chat:status()),
    ?assertEqual(none, unexpected_call(send))
end) end}.

malformed_reply_requires_history_before_resend_test_() -> {timeout, 15, fun() -> with_ui(fun() ->
    open_loaded(<<"a">>, []),
    {ok, _} = erm_chat:send(<<"question">>),
    Send = api_call(send),
    answer(Send, {ok, #{<<"reply">> => <<"incomplete response">>}}),
    Get = api_call(get),
    [User, _] = messages(<<"a">>, <<"question">>, <<"answer">>),
    answer(Get, history(<<"a">>, [User])), await_idle(),
    ?assertMatch(#{pending := 1, message_count := 1}, erm_chat:status()),
    ?assertEqual({error, pending_request}, erm_chat:send(<<"same question">>)),
    ?assertEqual(none, unexpected_call(send))
end) end}.

status_and_diagnostics_redact_token_test_() -> {timeout, 15, fun() -> with_ui(fun() ->
    CrashStatus = #{state => #{token => ?TOKEN}, reason => {error, ?TOKEN},
                    message => {configure, ?TOKEN}, log => [{in, ?TOKEN}]},
    ?assertEqual(#{state => redacted, reason => redacted, message => redacted, log => []},
                 erm_chat:format_status(CrashStatus)),
    Public = [erm_chat:status(), sys:get_status(erm_chat), objects()],
    ?assertEqual(nomatch, binary:match(term_to_binary(Public), ?TOKEN)),
    ?assertEqual(<<>>, text(erm_chat_token)),
    ?assertMatch(#{credentials_configured := true}, erm_chat:status())
end) end}.

window_close_stops_workers_and_cleans_widgets_test_() -> {timeout, 15, fun() -> with_ui(fun() ->
    GsPid = whereis(gtkgs), ControllerPid = whereis(gtknode4),
    OtherWindow = gtkgs:create(window, other_application_window, gtkgs:server(), []),
    OtherEntry = gtkgs:create(entry, OtherWindow, [{text, <<"Other app stays alive">>}]),
    open_loaded(<<"a">>, []),
    {ok, _} = erm_chat:send(<<"waiting">>),
    Send = api_call(send),
    WorkerMonitor = monitor(process, worker(Send)),
    UiMonitor = monitor(process, whereis(erm_chat)),
    inject(erm_chat_window, destroy, #{}),
    await_down(UiMonitor), await_down(WorkerMonitor),
    ?assertEqual(GsPid, whereis(gtkgs)),
    ?assertEqual(ControllerPid, whereis(gtknode4)),
    ?assertEqual(<<"Other app stays alive">>, gtkgs:read(OtherEntry, text)),
    ?assertEqual(2, maps:size(objects())),
    ?assertEqual(not_started, erm_chat:status()),
    ?assertEqual({ok, #{}}, gtknode4:call(test_stylesheets)),
    ok = gtkgs:destroy(OtherWindow),
    ?assertEqual(#{}, objects())
end) end}.

single_window_rule_is_enforced_test_() -> {timeout, 10, fun() -> with_backend(2, fun() ->
    Result = gtkgs:create_tree(gtkgs:server(), [
        {window, bad_window, [], [{label, first_child, []}, {label, second_child, []}]}
    ]),
    ?assertMatch({error, _}, Result),
    ?assertEqual(#{}, objects())
end) end}.

old_native_binary_is_rejected_test_() -> {timeout, 10, fun() -> with_backend(absent, fun() ->
    Result = erm_chat:start(options()),
    ?assertMatch({error, _}, Result),
    ?assertNotEqual(nomatch, binary:match(term_to_binary(Result), <<"gtknode4_rebuild_required">>)),
    ?assertEqual(#{}, objects()),
    ?assertEqual(not_started, erm_chat:status())
end) end}.

initial_auth_error_is_visible_test_() -> {timeout, 10, fun() -> with_backend(2, fun() ->
    {ok, _} = erm_chat:start(options()),
    List = api_call(list),
    answer(List, {error, #{kind => unauthenticated, uncertain => false,
                          message => <<"Sign in with a valid ECAI token.">>}}),
    answer(api_call(personalities), {ok, #{<<"items">> => []}}),
    answer(api_call(projects), {ok, #{<<"projects">> => []}}),
    await_idle(),
    ?assert(lists:member(<<"Sign in with a valid ECAI token.">>, text_values()))
end) end}.

search_uses_standard_result_shape_test_() -> {timeout, 10, fun() -> with_ui(fun() ->
    key(erm_chat_search, 'Return', <<"elliptic">>),
    Search = api_call(search),
    ?assertEqual([<<"elliptic">>], args(Search)),
    answer(Search, {ok, #{<<"results">> => [#{<<"conversation_id">> => <<"found">>,
        <<"title">> => <<"Found conversation">>, <<"snippet">> => <<"elliptic curves">>}]}}),
    await_idle(),
    click_label(<<"Found conversation">>),
    Get = api_call(get), ?assertEqual([<<"found">>], args(Get)),
    answer(Get, history(<<"found">>, [])), await_idle()
end) end}.

with_ui(Fun) -> with_backend(2, fun() ->
    {ok, _} = erm_chat:start(options()),
    answer_bootstrap(),
    await_idle(), Fun()
end).

answer_bootstrap() ->
    answer(api_call(list), list_reply()),
    answer(api_call(personalities), {ok, #{<<"items">> => [#{<<"ref">> => <<"default">>, <<"name">> => <<"ECAI">>}]}}),
    answer(api_call(projects), {ok, #{<<"projects">> => []}}).

with_backend(Capability, Fun) ->
    flush_api_calls(),
    OldLog = application:get_env(erm, log_to_file),
    OldChat = application:get_env(erm, chat),
    application:set_env(erm, log_to_file, false), application:set_env(erm, chat, #{}),
    persistent_term:put({erm_chat_test_api, owner}, self()),
    {ok, Sup} = gtknode4_sup:start_link(#{mode => fake, backend => erm_chat_test_backend,
        backend_opts => #{chat_ui => Capability}}),
    unlink(Sup),
    try
        ok = gtknode4:await_ready(1000), Fun()
    after
        _ = try erm_chat:stop() catch _:_ -> ok end,
        _ = try gen_server:stop(Sup) catch _:_ -> ok end,
        persistent_term:erase({erm_chat_test_api, owner}),
        restore_env(log_to_file, OldLog), restore_env(chat, OldChat)
    end.

restore_env(Key, undefined) -> application:unset_env(erm, Key);
restore_env(Key, {ok, Value}) -> application:set_env(erm, Key, Value).
options() -> #{token => ?TOKEN, base_url => <<"http://127.0.0.1:9003">>, api_module => erm_chat_test_api}.

api_call(Function) -> receive
    {chat_api_call, Function, Pid, Ref, Args} ->
        case is_process_alive(Pid) of
            true -> {Pid, Ref, Args}; false -> api_call(Function)
        end
after 2000 -> error({missing_api_call, Function, erm_chat:status()}) end.
answer({Pid, Ref, _}, Result) -> Pid ! {chat_api_reply, Ref, Result}, ok.
args({_, _, Arguments}) -> Arguments.
worker({Pid, _, _}) -> Pid.
unexpected_call(Function) -> receive {chat_api_call, Function, _, _, _} -> unexpected after 0 -> none end.
drain_optional_list() -> receive
    {chat_api_call, list, Pid, Ref, Arguments} ->
        answer({Pid, Ref, Arguments}, list_reply()), drain_optional_list()
after 0 -> ok end.
flush_api_calls() -> receive
    {chat_api_call, _, _, _, _} -> flush_api_calls()
after 0 -> ok end.
await_down(Monitor) -> receive {'DOWN', Monitor, process, _, _} -> ok after 2000 -> error(worker_did_not_stop) end.

conversation(<<"a">>, _) -> conversation_meta(<<"a">>, <<"Alpha">>);
conversation(<<"b">>, _) -> conversation_meta(<<"b">>, <<"Beta">>);
conversation(Id, Title) -> conversation_meta(Id, Title).
conversation_meta(Id, Title) -> #{<<"id">> => Id, <<"title">> => Title,
    <<"personality_ref">> => <<"default">>, <<"pinned">> => false, <<"project_id">> => null}.
list_reply() -> {ok, #{<<"conversations">> => [conversation(<<"a">>, <<>>), conversation(<<"b">>, <<>>)]}}.
messages(Id, User, Assistant) -> [message(Id, 1, <<"user">>, User), message(Id, 2, <<"assistant">>, Assistant)].
message(Id, Seq, Role, Content) -> #{<<"id">> => <<Id/binary, "-", (integer_to_binary(Seq))/binary>>,
    <<"conversation_id">> => Id, <<"seq">> => Seq, <<"role">> => Role, <<"content">> => Content}.
history(Id, Messages) -> {ok, #{<<"conversation">> => conversation(Id, <<"Conversation">>), <<"messages">> => Messages}}.
reply(Id, UserText, AssistantText) ->
    [User, Assistant] = messages(Id, UserText, AssistantText),
    {ok, #{<<"conversation">> => conversation(Id, <<"Conversation">>),
           <<"user_message">> => User, <<"assistant_message">> => Assistant,
           <<"reply">> => AssistantText}}.

open_loaded(Id, Messages) ->
    ok = erm_chat:open(Id), Get = api_call(get), ?assertEqual([Id], args(Get)),
    answer(Get, history(Id, Messages)), await_idle().
await_idle() -> await_status(fun(#{requests := N}) -> N =:= 0 end).
await_status(Pred) -> await(fun() -> case erm_chat:status() of M when is_map(M) -> Pred(M); _ -> false end end).
await(Fun) -> await(Fun, 400).
await(_, 0) -> error({condition_timeout, erm_chat:status()});
await(Fun, Left) ->
    drain_optional_list(),
    case Fun() of true -> ok; _ -> receive after 5 -> await(Fun, Left - 1) end end.

objects() -> {ok, Objects} = gtknode4:call(test_objects), Objects.
named(Name) ->
    [Id] = [I || {I, #{props := Props}} <- maps:to_list(objects()),
                 maps:get(automation_id, Props, undefined) =:= atom_to_binary(Name, utf8)], Id.
props(Id) -> #{props := Props} = maps:get(Id, objects()), Props.
prop(Name, Key) -> maps:get(Key, props(named(Name)), undefined).
text(Name) -> prop(Name, text).
inject(Name, Event, Payload) -> ok = gtknode4:call({inject, named(Name), Event, Payload}).
%% GTK's secret entry emits activate with redacted text. A fake keypress
%% would replace the actual password with the empty event payload.
key(erm_chat_login_password = Name, 'Return', <<>>) ->
    inject(Name, activate, #{key => 'Return', text => <<>>});
key(Name, Key, Text) -> inject(Name, keypress, #{key => Key, text => Text}).
type_text(Name, Text) -> inject(Name, change, #{text => Text}).
click_label(Label) ->
    [Id] = [I || {I, #{type := button, props := Props}} <- maps:to_list(objects()),
                maps:get(label, Props, undefined) =:= Label],
    ok = gtknode4:call({inject, Id, click, #{}}).
markup_values() -> [M || #{props := P} <- maps:values(objects()),
                         M <- [maps:get(markup, P, undefined)], is_binary(M)].
text_values() -> [T || #{props := P} <- maps:values(objects()),
                       T <- [maps:get(text, P, undefined)], is_binary(T)].
