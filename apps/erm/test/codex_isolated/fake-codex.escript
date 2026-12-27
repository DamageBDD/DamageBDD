#!/usr/bin/env escript
%%! +S 1:1 +A 1 -start_epmd false -no_dot_erlang
%% Offline protocol fixture. Only run with a disposable CODEX_HOME and scratch.
-mode(compile).
-define(FILEPATH, "apps/erm/example").

main(["app-server"|Args]) ->
    Dir = os:getenv("CODEX_HOME"),
    true = filelib:is_regular(filename:join(Dir,"erm-test-fixture")),
    false = filelib:is_dir(".git"),
    ok = io:setopts(standard_io,[binary,{encoding,unicode}]),
    {ok,Cwd} = file:get_cwd(),
    Log = filename:join(Dir,"requests-" ++ os:getpid() ++ ".jsonl"),
    loop(#{dir=>Dir,log=>Log,args=>Args,cwd=>unicode:characters_to_binary(Cwd)}).

loop(S=#{log:=Log}) ->
    case io:get_line(standard_io,"") of
        eof -> ok;
        Bin when is_binary(Bin) ->
            ok = file:write_file(Log,Bin,[append]),
            Request = json:decode(Bin),
            Next = try handle(Request,S)
                   catch error:function_clause ->
                       emit(#{id=>maps:get(<<"id">>,Request,null),
                              error=>#{code=>-32601,message=><<"Unrecognized fixture method">>}}),
                       S
                   end,
            loop(Next)
    end.

emit(Map) -> io:put_chars([json:encode(Map),"\n"]).
notify(Method,Params) -> emit(#{method=>Method,params=>Params}).
reply(Id,Result) -> emit(#{id=>Id,result=>Result}).
uuid() ->
    <<A:8/binary,B:4/binary,C:4/binary,D:4/binary,E/binary>> =
        binary:encode_hex(crypto:strong_rand_bytes(16),lowercase),
    <<A/binary,"-",B/binary,"-",C/binary,"-",D/binary,"-",E/binary>>.

handle(#{<<"method">>:=<<"initialize">>,<<"id">>:=Id},S=#{dir:=Dir}) ->
    reply(Id,#{userAgent=><<"erm-protocol-test/1">>,codexHome=>unicode:characters_to_binary(Dir),
               platformFamily=><<"unix">>,platformOs=><<"linux">>}),
    S#{initialized=>false};
handle(#{<<"method">>:=<<"initialized">>},S=#{initialized:=false}) ->
    S#{initialized:=true};
handle(#{<<"method">>:=<<"config/read">>,<<"id">>:=Id},S=#{initialized:=true,dir:=Dir}) ->
    Profile = #{extends=><<":workspace">>,workspace_roots=>null,
                filesystem=>#{<<":root">>=><<"deny">>,<<":minimal">>=><<"read">>,
                              <<":tmpdir">>=><<"deny">>,<<":slash_tmp">>=><<"deny">>},
                network=>#{enabled=>filelib:is_file(filename:join(Dir,"unsafe-config"))}},
    Features = maps:from_keys([apps,browser_use,computer_use,hooks,image_generation,
                               in_app_browser,memories,multi_agent_v2,plugins,remote_plugin,
                               shell_snapshot,skill_mcp_dependency_install],false),
    Config = #{sandbox_mode=>null,sandbox_workspace_write=>null,
               default_permissions=><<"erm-snapshot">>,permissions=>#{<<"erm-snapshot">>=>Profile},
               features=>Features,agents=>#{enabled=>false},approval_policy=><<"never">>,mcp_servers=>#{}},
    reply(Id,#{config=>Config,origins=>#{}}), S;
handle(#{<<"method">>:=<<"account/read">>,<<"id">>:=Id},S=#{dir:=Dir,initialized:=true}) ->
    Account = case {filelib:is_file(filename:join(Dir,"no-auth")),
                    filelib:is_file(filename:join(Dir,"api-auth"))} of
        {true,_} -> null;
        {_,true} -> #{type=><<"apiKey">>};
        _ ->
            Email = case filelib:is_file(filename:join(Dir,"other-user")) of
                true -> <<"other@example.invalid">>;
                false -> <<"nobody@example.invalid">>
            end,
            #{type=><<"chatgpt">>,email=>Email,planType=><<"pro">>}
    end,
    reply(Id,#{account=>Account,requiresOpenaiAuth=>true}),S;
handle(#{<<"method">>:=<<"command/exec">>,<<"id">>:=Id,
         <<"params">>:=#{<<"cwd">>:=Cwd,<<"permissionProfile">>:=<<"erm-snapshot">>}=Params},
       S=#{dir:=Dir,cwd:=Cwd}) ->
    false = maps:is_key(<<"sandboxPolicy">>,Params),
    case filelib:is_file(filename:join(Dir,"no-shell")) of
        true -> reply(Id,#{exitCode=>1,stdout=><<>>,stderr=><<"bwrap: private-failure-marker">>});
        false -> reply(Id,#{exitCode=>0,stdout=><<"erm-ok">>,stderr=><<>>})
    end,S;
handle(#{<<"method">>:=<<"thread/start">>,<<"id">>:=Id,<<"params">>:=Params},S=#{initialized:=true}) ->
    T = uuid(),
    Result = thread(T,Params,S),
    %% A failing permission check can immediately close the pipe. Deliver
    %% both records together before that first response is consumed.
    io:put_chars([json:encode(#{id=>Id,result=>Result}),"\n",
                  json:encode(#{method=><<"thread/started">>,params=>maps:with([thread],Result)}),"\n"]),
    S#{thread=>T};
handle(#{<<"method">>:=<<"thread/resume">>,<<"id">>:=Id,<<"params">>:=Params},S=#{initialized:=true}) ->
    T = maps:get(<<"threadId">>,Params),
    reply(Id,thread(T,Params,S)),S#{thread=>T};
handle(#{<<"method">>:=<<"turn/start">>,<<"id">>:=Id,
         <<"params">>:=#{<<"threadId">>:=T,<<"input">>:=Input}},S=#{thread:=T}) ->
    Text = iolist_to_binary([B || #{<<"text">>:=B} <- Input]),
    case mode(Text) of
        <<"expired">> ->
            emit(#{id=>Id,error=>#{code=>-32000,message=><<"private-marker">>,
                                  data=>#{codexErrorInfo=><<"unauthorized">>}}}),
            S;
        <<"earlyreject">> ->
            emit(#{id=>Id,error=>#{code=>-32602,message=><<"First turn rejected before rollout">>}}),
            S;
        Mode ->
            Turn = #{id=>uuid(),items=>[],status=><<"inProgress">>},
            reply(Id,#{turn=>Turn}),
            notify(<<"turn/started">>,#{threadId=>T,turn=>Turn}),
            turn(Mode,S#{turn=>Turn})
    end;
handle(#{<<"method">>:=<<"turn/steer">>,<<"id">>:=Id,
         <<"params">>:=#{<<"threadId">>:=T,<<"expectedTurnId">>:=U,
             <<"input">>:=[#{<<"type">>:=<<"text">>,<<"text">>:=Text}]}},
       S=#{thread:=T,turn:=#{id:=U}}) ->
    case Text of
        <<"rejected">> -> emit(#{id=>Id,error=>#{code=>-32602,message=><<"Rejected">>}});
        _ -> reply(Id,#{turnId=>U})
    end,S;
handle(#{<<"id">>:=<<"wrong-turn">>,<<"error">>:=_},S) ->
    ask(<<"files">>,<<"erm_list_files">>,#{},S);
handle(#{<<"id">>:=<<"files">>,<<"result">>:=#{<<"success">>:=true,
         <<"contentItems">>:=[#{<<"type">>:=<<"inputText">>,<<"text">>:=List}]}},S) ->
    #{<<"paths">>:=[<<"apps/erm/example">>]} = json:decode(List),
    ask(<<"excluded">>,<<"erm_read_file">>,#{path=><<"apps/erm/.env">>},S);
handle(#{<<"id">>:=<<"excluded">>,<<"result">>:=#{<<"success">>:=false}},S) ->
    ask(<<"hidden-search">>,<<"erm_read_file">>,#{path=><<"apps/erm/.env">>,find=><<"e">>},S);
handle(#{<<"id">>:=<<"hidden-search">>,<<"result">>:=#{<<"success">>:=false}},S) ->
    ask(<<"excluded-before">>,<<"erm_read_file">>,#{path=><<"apps/erm/.env">>,find=><<"before">>},S);
handle(#{<<"id">>:=<<"excluded-before">>,<<"result">>:=#{<<"success">>:=false}},S) ->
    ask(<<"search">>,<<"erm_read_file">>,#{path=><<"apps/erm/example">>,find=><<"e">>},S);
handle(#{<<"id">>:=<<"search">>,<<"result">>:=#{<<"success">>:=true,
         <<"contentItems">>:=[#{<<"type">>:=<<"inputText">>,<<"text">>:=Body}]}},S) ->
    #{<<"matches">>:=[#{<<"offset">>:=1,<<"preview">>:=<<"efore\n">>},
                       #{<<"offset">>:=5,<<"preview">>:=<<"e\n">>}],
      <<"next_offset">>:=null} = json:decode(Body),
    ask(<<"source">>,<<"erm_read_file">>,#{path=><<"apps/erm/example">>},S);
handle(#{<<"id">>:=<<"source">>,<<"result">>:=#{<<"success">>:=true,
         <<"contentItems">>:=[#{<<"type">>:=<<"inputText">>,<<"text">>:=Body}]}},S) ->
    #{<<"text">>:=<<"before\n">>,<<"next_offset">>:=null} = json:decode(Body),
    done(<<"completed">>,S);
handle(#{<<"id">>:=<<"test-approval">>,<<"result">>:=#{<<"decision">>:=<<"decline">>}},
       S=#{approval:=waiting}) ->
    done(<<"completed">>,maps:remove(approval,S));
handle(#{<<"id">>:=<<"test-approval">>},S=#{approval:=waiting}) ->
    done(<<"failed">>,maps:remove(approval,S));
handle(#{<<"method">>:=<<"turn/interrupt">>,<<"id">>:=Id,
         <<"params">>:=#{<<"threadId">>:=T,<<"turnId">>:=U}},S=#{thread:=T,turn:=#{id:=U}}) ->
    reply(Id,#{}),done(<<"interrupted">>,S);
handle(#{<<"method">>:=<<"thread/unsubscribe">>,<<"id">>:=Id},S) ->
    reply(Id,#{status=><<"unsubscribed">>}),S.

thread(T,Params,#{cwd:=Cwd,dir:=Dir,args:=Args}) ->
    Cwd = maps:get(<<"cwd">>,Params,Cwd),
    Requested = maps:get(<<"modelProvider">>,Params),
    true = lists:member("model_provider=\"" ++ binary_to_list(Requested) ++ "\"",Args),
    Provider = case filelib:is_file(filename:join(Dir,"wrong-provider")) of
        true -> <<"unexpected">>;
        false -> Requested
    end,
    Model = maps:get(<<"model">>,Params,<<"fixture">>),
    Time = erlang:system_time(second),
    #{thread=>#{id=>T,sessionId=>T,cwd=>Cwd,projectId=>null,turns=>[],ephemeral=>false,
                createdAt=>Time,updatedAt=>Time,source=><<"vscode">>,preview=><<>>,
                status=>#{type=><<"idle">>},modelProvider=>Provider,cliVersion=><<"0.172.0">>},
      cwd=>Cwd,modelProvider=>Provider,model=>Model,approvalsReviewer=><<"user">>,
      activePermissionProfile=>#{id=><<"erm-snapshot">>,extends=><<":workspace">>},
      runtimeWorkspaceRoots=>[Cwd],approvalPolicy=><<"never">>,
      sandbox=>#{type=><<"workspaceWrite">>,networkAccess=>filelib:is_file(filename:join(Dir,"unsafe-thread")),
                 writableRoots=>[],excludeSlashTmp=>true,excludeTmpdirEnvVar=>true}}.

ask(Id,Tool,Args,S=#{thread:=T,turn:=#{id:=U}}) ->
    Turn = case Id of <<"wrong-turn">> -> uuid(); _ -> U end,
    emit(#{id=>Id,method=><<"item/tool/call">>,
           params=>#{callId=>uuid(),threadId=>T,turnId=>Turn,tool=>Tool,arguments=>Args}}),S.

mode(<<"ERM automatic correction.",_/binary>>) -> <<"beta">>;
mode(<<"Resolve these bounded diff3 blocks only.",_/binary>>=Text) ->
    Data = lists:last(binary:split(Text,<<"\n">>,[global])),
    {proposal,iolist_to_binary(json:encode([[Id,<<"combined\n">>] ||
        [Id,<<"apps/erm/example">>,<<"before\n">>,<<"concurrent\n">>,<<"alpha\n">>] <- json:decode(Data)]))};
mode(Text) ->
    case re:run(Text,<<"fixture-(alpha|beta|wait|fail|crash|foreign|approval|earlyreject|expired|logout|unauthorized|autherror|nochange|browse)">>,[global,{capture,[1],binary}]) of
        {match,Matches} -> hd(lists:last(Matches));
        nomatch -> <<"nochange">>
    end.

turn({proposal,Answer},S=#{thread:=T,turn:=#{id:=U}}) ->
    Item = #{type=><<"agentMessage">>,id=>uuid(),text=>Answer,phase=><<"final_answer">>},
    notify(<<"item/completed">>,#{threadId=>T,turnId=>U,item=>Item}),
    done(<<"completed">>,S);
turn(Mode,S=#{thread:=T,turn:=#{id:=U}}) ->
    Changes = lists:member(Mode,[<<"alpha">>,<<"beta">>,<<"wait">>,<<"fail">>,<<"crash">>,<<"logout">>]),
    case Changes of
        true ->
            {ok,_} = file:read_file(?FILEPATH),
            ok = file:write_file(?FILEPATH,<<Mode/binary,"\n">>);
        false -> ok
    end,
    Ident = #{threadId=>T,turnId=>U},
    ItemId = uuid(),
    Delta = Ident#{itemId=>ItemId},
    case Mode of
        <<"foreign">> ->
            Auth = #{codexErrorInfo=><<"unauthorized">>},
            notify(<<"error">>,Ident#{error=>Auth,willRetry=>true}),
            notify(<<"error">>,Ident#{turnId=>uuid(),error=>Auth,willRetry=>false}),
            notify(<<"item/agentMessage/delta">>,Delta#{threadId=>uuid(),delta=><<"wrong thread">>}),
            notify(<<"item/agentMessage/delta">>,Delta#{turnId=>uuid(),delta=><<"wrong turn">>});
        _ -> ok
    end,
    notify(<<"item/agentMessage/delta">>,Delta#{delta=><<"Fixture ">>}),
    notify(<<"item/agentMessage/delta">>,Delta#{delta=>Mode}),
    case Mode of
        <<"autherror">> ->
            notify(<<"error">>,Ident#{willRetry=>false,error=>#{codexErrorInfo=>
                #{httpConnectionFailed=>#{httpStatusCode=>401}}}}),S;
        <<"logout">> ->
            notify(<<"account/updated">>,#{authMode=>null,planType=>null}),S;
        <<"unauthorized">> ->
            Turn = maps:get(turn,S),
            Error = #{message=><<"Your refresh token has expired private-marker">>},
            notify(<<"turn/completed">>,Ident#{turn=>Turn#{status:=<<"failed">>,error=>Error}}),
            maps:remove(turn,S);
        <<"wait">> -> S;
        <<"browse">> -> ask(<<"wrong-turn">>,<<"erm_list_files">>,#{},S);
        <<"approval">> ->
            emit(#{id=><<"test-approval">>,method=><<"item/commandExecution/requestApproval">>,
                   params=>Delta#{command=><<"echo fixture">>}}),
            S#{approval=>waiting};
        <<"crash">> -> halt(34);
        <<"fail">> -> done(<<"failed">>,S);
        _ ->
            Item = #{type=><<"agentMessage">>,id=>ItemId,text=><<"Fixture ",Mode/binary>>,phase=><<"final_answer">>},
            notify(<<"item/completed">>,Ident#{item=>Item,completedAtMs=>erlang:system_time(millisecond)}),
            case Changes of
                true ->
                    %% A preview can disagree with disk. Only actual staged bytes may be submitted.
                    Diff = <<"diff --git a/apps/erm/example b/apps/erm/example\n--- a/apps/erm/example\n"
                             "+++ b/apps/erm/example\n@@ -1 +1 @@\n-before\n+preview-only\n">>,
                    notify(<<"turn/diff/updated">>,Ident#{diff=>Diff});
                false -> ok
            end,
            done(<<"completed">>,S)
    end.

done(Status,S=#{thread:=T,turn:=Turn}) ->
    Error = case Status of <<"failed">> -> #{message=><<"Fixture stopped before completion">>}; _ -> null end,
    notify(<<"turn/completed">>,#{threadId=>T,turn=>Turn#{status:=Status,error=>Error}}),
    maps:remove(turn,S).
