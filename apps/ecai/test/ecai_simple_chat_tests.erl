-module(ecai_simple_chat_tests).
-include_lib("eunit/include/eunit.hrl").

%% Exercise the actual route table and templates without starting a listener.
guest_page(Host, Path) ->
    Dispatch = trails:single_host_compile(ecai_dashboard:trails()),
    Req0 = #{host => Host, path => Path, qs => <<>>, method => <<"GET">>},
    {ok, Req, #{handler := ecai_dashboard, handler_opts := Opts}} =
        cowboy_router:execute(Req0, #{dispatch => Dispatch}),
    {cowboy_rest, Req, State} = ecai_dashboard:init(Req, Opts),
    {Body, _, _} = ecai_dashboard:to_html(Req, State),
    iolist_to_binary(Body).

contains(Html, Marker) ->
    binary:match(Html, Marker) =/= nomatch.

simple_chat(Html) ->
    ?assert(contains(Html, <<"id=\"simpleChat\"">>)),
    ?assert(contains(Html, <<"id=\"composer\"">>)),
    ?assert(contains(Html, <<"/static/css/ecai-chat.css">>)),
    ?assert(contains(Html, <<"/static/js/ecai-chat.js">>)),
    ?assertNot(contains(Html, <<"/static/js/ecai.js">>)),
    ?assertNot(contains(Html, <<"/static/js/ecai-console.js">>)),
    ?assertEqual(1, length(binary:matches(Html, <<"id=\"login-modal\"">>))),
    ?assert(contains(Html, <<"data-auth-callback-path=\"/\"">>)),
    ?assert(contains(Html, <<"data-auth-auto-open=\"false\"">>)),
    History = application:get_env(ecai, conversation_history_enabled, true),
    ?assertEqual(History =/= true, contains(Html, <<"data-single-turn">>)).

chat_host_test() ->
    simple_chat(guest_page(<<"ecai.chat">>, <<"/">>)).

chat_alias_test() ->
    simple_chat(guest_page(<<"ecai.chat">>, <<"/chat">>)),
    simple_chat(guest_page(<<"ecai.damagebdd.com">>, <<"/chat">>)).

dashboard_test() ->
    console(guest_page(<<"ecai.chat">>, <<"/dashboard">>)),
    case application:get_env(ecai, default_page, "ecai_console.mustache") of
        "ecai_console.mustache" -> console(guest_page(<<"ecai.damagebdd.com">>, <<"/">>));
        _ -> ok
    end.

console(Html) ->
    ?assert(contains(Html, <<"id=\"ecaiConsole\"">>)),
    ?assert(contains(Html, <<"data-auth-callback-path=\"/dashboard\"">>)),
    ?assertNot(contains(Html, <<"id=\"simpleChat\"">>)).

%% Cover both template branches without changing the running node's settings.
history_flag_test() ->
    lists:foreach(fun(Enabled) ->
        Html = damage_utils:load_template(ecai, "ui/dashboard/ecai_chat.mustache",
            #{has_chat_history => Enabled}),
        ?assertEqual(not Enabled, contains(Html, <<"data-single-turn">>))
    end, [true, false]).
