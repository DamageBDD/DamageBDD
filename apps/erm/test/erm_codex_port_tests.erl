%% The child fixture is an Erlang escript. It does not need Codex, login or a
%% network connection. Exercise the OS process and binary stream boundaries.
-module(erm_codex_port_tests).
-include_lib("eunit/include/eunit.hrl").
-export([fixture_main/1]).

close_twice_test() ->
    Port = open_port({spawn_executable,os:find_executable("cat")},[binary]),
    State = #{port=>Port,pending=>#{}},
    ?assertEqual(ok,erm_codex_port:terminate(normal,State)),
    ?assertEqual(undefined,erlang:port_info(Port)),
    ?assertEqual(ok,erm_codex_port:terminate(normal,State)).

transport_test_() ->
    [{Label,{timeout,25,fun() -> fixture(Test) end}} || {Label,Test} <- [
        {"snapshot cwd, clean environment and permission profile",fun environment/2},
        {"invalid executable and snapshot settings fail closed",fun invalid/2},
        {"fragmented UTF-8 and coalesced events",fun chunks/2},
        {"out-of-order replies and bidirectional request IDs",fun concurrent/2},
        {"late replies, RPC errors and server notifications",fun errors/2},
        {"logout wins over a coalesced success reply",fun signed_out/2},
        {"malformed JSON cancels pending requests",fun malformed/2},
        {"frame size is bounded before JSON parsing",fun too_large/2},
        {"unexpected process exit and pending callers",fun exited/2},
        {"orphaned transport stops with its owner",fun owner_down/2}
    ]].

fixture(Test) ->
    Dir = <<"/tmp/erm transport $ (",(binary:encode_hex(crypto:strong_rand_bytes(12)))/binary,")">>,
    ok = file:make_dir(Dir),
    ok = file:change_mode(Dir,8#700),
    Exe = filename:join(Dir,<<"fake codex">>),
    BeamPath = filename:dirname(filename:absname(code:which(?MODULE))),
    Env = [{"ERM_CODEX_BIN",Exe},{"CODEX_HOME",Dir},{"OPENAI_API_KEY",<<"test-only">>},
           {"GIT_DIR",<<"test-only">>},{"ERM_BACKEND_TOKEN",<<"test-only">>}],
    Old = [{K,os:getenv(K)} || {K,_} <- Env],
    try
        ok = file:write_file(Exe,io_lib:format(
            "#!/usr/bin/env escript~n%%! +S 2:2 +A 1 -start_epmd false~n"
            "main(Args) -> true = code:add_patha(~p), erm_codex_port_tests:fixture_main(Args).~n",
            [BeamPath])),
        ok = file:change_mode(Exe,8#700),
        [os:putenv(K,binary_to_list(V)) || {K,V} <- Env],
        {ok,P} = erm_codex_port:start_link(self(),Dir),
        try
            {ok,Info} = req(P,<<"hello">>),
            Test(P,Info)
        after erm_codex_port:stop(P) end
    after
        [case V of false -> os:unsetenv(K); _ -> os:putenv(K,V) end || {K,V} <- Old],
        file:del_dir_r(Dir)
    end.

req(P,M) -> erm_codex_port:request(P,M,#{},10000).

environment(_,#{<<"cwd">>:=Dir,<<"clean">>:=Clean,<<"args">>:=Args}) ->
    ?assertEqual(list_to_binary(os:getenv("CODEX_HOME")),Dir),
    ?assert(Clean),
    ?assertMatch([<<"app-server">>,<<"--listen">>,<<"stdio://">>|_],Args),
    [?assert(lists:member(Setting,Args)) || Setting <- [
        <<"permissions.erm-snapshot.filesystem.:root=\"deny\"">>,
        <<"permissions.erm-snapshot.filesystem.:minimal=\"read\"">>,
        <<"permissions.erm-snapshot.filesystem.:tmpdir=\"deny\"">>,
        <<"permissions.erm-snapshot.filesystem.:slash_tmp=\"deny\"">>,
        <<"permissions.erm-snapshot.network.enabled=false">>,
        <<"shell_environment_policy.inherit=\"none\"">>,
        <<"shell_environment_policy.set.PATH=\"/usr/bin:/bin\"">>,
        <<"approval_policy=\"never\"">>,<<"features.hooks=false">>,<<"features.plugins=false">>]].

invalid(_,#{<<"cwd">>:=Dir}) ->
    ?assertMatch({error,_},erm_codex_port:start_link(self(),<<"relative">>)),
    os:putenv("ERM_CODEX_BIN","./codex"),
    ?assertMatch({error,<<"ERM_CODEX_BIN",_/binary>>},erm_codex_port:start_link(self(),Dir)),
    os:putenv("ERM_CODEX_BIN",binary_to_list(filename:join(Dir,<<"missing">>))),
    ?assertMatch({error,_},erm_codex_port:start_link(self(),Dir)).

chunks(P,_) ->
    ?assertEqual({ok,<<"complete">>},req(P,<<"split">>)),
    receive {codex_rpc,P,<<"part">>,#{<<"delta">>:=Text}} ->
        ?assertEqual(<<"café"/utf8>>,Text)
    after 2000 -> error(no_first_frame) end,
    receive {codex_rpc,P,<<"end">>,#{}} -> ok after 2000 -> error(no_second_frame) end.

concurrent(P,_) ->
    Parent = self(),
    spawn(fun() -> Parent ! {slow,req(P,<<"slow">>)} end),
    receive
        {codex_request,P,ServerId,<<"ask">>,#{}} ->
            ?assertEqual(ok,erm_codex_port:respond(P,ServerId,{ok,#{<<"answer">>=>true}}))
    after 2000 -> error(no_server_request) end,
    ?assertEqual({ok,<<"second">>},req(P,<<"fast">>)),
    receive {slow,Result} -> ?assertEqual({ok,<<"first">>},Result)
    after 2000 -> error(no_reply) end.

errors(P,_) ->
    ?assertMatch({error,<<"Codex request timed out">>},erm_codex_port:request(P,<<"delay">>,#{},40)),
    ?assertEqual({error,<<"bad request">>},req(P,<<"reject">>)),
    ok = erm_codex_port:notify(P,<<"notify">>,#{<<"key">>=>4}),
    receive {codex_request,P,<<"id">>,<<"unsupported">>,#{<<"key">>:=4}} ->
        ok = erm_codex_port:respond(P,<<"id">>,{error,<<"unsupported">>})
    after 2000 -> error(no_request) end,
    ?assertEqual({ok,true},req(P,<<"alive">>)).

signed_out(P,_) -> closed(P,<<"logout">>,login_required).
malformed(P,_) -> closed(P,<<"garbage">>,<<"Invalid Codex JSON-RPC frame">>).
too_large(P,_) -> closed(P,<<"large">>,<<"Codex JSON-RPC frame exceeds 32 MiB">>).
exited(P,_) -> closed(P,<<"die">>,<<"Codex App Server exited (status 23)">>).

closed(P,Method,Expected) ->
    M = monitor(process,P),
    ?assertEqual({error,Expected},req(P,Method)),
    receive {codex_closed,P,Expected} -> ok after 2000 -> error(no_close_event) end,
    receive {'DOWN',M,process,P,normal} -> ok after 2000 -> error(still_running) end,
    ?assertMatch({error,_},req(P,<<"gone">>)).

owner_down(_,#{<<"cwd">>:=Dir}) ->
    Owner = spawn(fun() -> receive stop -> ok end end),
    {ok,P} = erm_codex_port:start_link(Owner,Dir),
    {ok,_} = req(P,<<"hello">>),
    M = monitor(process,P),
    Owner ! stop,
    receive {'DOWN',M,process,P,normal} -> ok after 2000 -> error(orphan) end.

fixture_main(Args) ->
    ok = io:setopts(standard_io,[binary,{encoding,latin1}]),
    #{<<"method">>:=<<"hello">>,<<"id">>:=Id} = read(),
    {ok,Dir} = file:get_cwd(),
    Clean = lists:all(fun(K) -> os:getenv(K) =:= false end,
        ["OPENAI_API_KEY","GIT_DIR","ERM_BACKEND_TOKEN","ERL_FLAGS"]),
    reply(Id,#{<<"cwd">>=>list_to_binary(Dir),<<"clean">>=>Clean,
               <<"args">>=>[list_to_binary(A) || A <- Args]}),
    loop().

read() ->
    case io:get_line(standard_io,"") of
        eof -> halt(0);
        Line -> json:decode(Line)
    end.

raw(Data) -> io:put_chars(standard_io,binary_to_list(iolist_to_binary(Data))).
emit(Map) -> raw([json:encode(Map),"\n"]).
reply(Id,V) -> emit(#{<<"id">>=>Id,<<"result">>=>V}).

loop() ->
    case read() of
        #{<<"method">>:=<<"split">>,<<"id">>:=Id} ->
            raw(["{\"method\":\"part\",\"params\":{\"delta\":\"caf",16#c3]),
            timer:sleep(50),
            raw([16#a9,"\"}}\r\n{\"method\":\"end\"}\n",json:encode(#{<<"id">>=>Id,
                <<"result">>=><<"complete">>}),"\n"]);
        #{<<"method">>:=<<"slow">>,<<"id">>:=Id} ->
            emit(#{<<"method">>=><<"ask">>,<<"id">>=>Id}),
            #{<<"id">>:=Id,<<"result">>:=#{<<"answer">>:=true}} = read(),
            #{<<"method">>:=<<"fast">>,<<"id">>:=Later} = read(),
            reply(Later,<<"second">>), reply(Id,<<"first">>);
        #{<<"method">>:=<<"delay">>,<<"id">>:=Id} -> timer:sleep(120), reply(Id,<<"expired">>);
        #{<<"method">>:=<<"reject">>,<<"id">>:=Id} ->
            emit(#{<<"id">>=>Id,<<"error">>=>#{<<"message">>=><<"bad\nrequest">>}});
        #{<<"method">>:=<<"notify">>,<<"params">>:=Params} ->
            emit(#{<<"id">>=><<"id">>,<<"method">>=><<"unsupported">>,<<"params">>=>Params}),
            #{<<"id">>:=<<"id">>,<<"error">>:=#{<<"code">> := -32601}} = read();
        #{<<"method">>:=<<"alive">>,<<"id">>:=Id} -> reply(Id,true);
        #{<<"method">>:=<<"logout">>,<<"id">>:=Id} ->
            raw([json:encode(#{method=><<"account/updated">>,params=>#{authMode=>null}}),"\n",
                 json:encode(#{id=>Id,result=>true}),"\n"]);
        #{<<"method">>:=<<"garbage">>} -> raw("invalid JSON\n");
        #{<<"method">>:=<<"large">>} ->
            Chunk = binary:copy(<<"x">>,65536),
            [file:write(standard_io,Chunk) || _ <- lists:seq(1,513)];
        #{<<"method">>:=<<"die">>} -> halt(23)
    end,
    loop().
