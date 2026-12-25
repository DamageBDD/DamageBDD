%% One Codex App Server per ERM session. The owner drives the protocol. No
%% request bodies, stderr, credentials or partial frames go to the ledger.
-module(erm_codex_port).
-behaviour(gen_server).
-export([start_link/2, start_link/3, request/4, request/5, notify/3, respond/3, stop/1]).
-export([login_required/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(MAX_FRAME, 32 bsl 20).
-define(MAX_PENDING, 64).
-define(CLOSED, <<"Codex App Server disconnected">>).

start_link(Owner,Cwd) when is_pid(Owner), is_binary(Cwd) ->
    start_link(Owner,Cwd,<<"openai">>).

start_link(Owner,Cwd,Provider) when is_pid(Owner), is_binary(Cwd), is_binary(Provider) ->
    gen_server:start_link(?MODULE,{Owner,Cwd,Provider},[]).

request(Pid,Method,Params,Timeout) when is_binary(Method), is_map(Params),
        is_integer(Timeout), Timeout > 0, Timeout < 16#ffffffff ->
    call(Pid,{request,Method,Params,Timeout},Timeout+1000).

%% Keep notifications in the owner's mailbox while waiting for a turn ID.
%% Before the ID arrives, Stop must be able to abandon the request and let
%% the owner close this turn's server even if the RPC never answers.
request(Pid,Method,Params,Timeout,Stopped) when is_function(Stopped,0),
        is_binary(Method), is_map(Params), is_integer(Timeout), Timeout > 0, Timeout < 16#ffffffff ->
    case Stopped() of
        true -> {error,<<"Codex request interrupted">>};
        false ->
            Ref = gen_server:send_request(Pid,{request,Method,Params,Timeout}),
            await_reply(Ref,erlang:monotonic_time(millisecond)+Timeout+1000,Stopped)
    end.

await_reply(Ref,End,Stopped) ->
    Remaining = End-erlang:monotonic_time(millisecond),
    case Remaining =< 0 orelse Stopped() of
        true ->
            _ = gen_server:receive_response(Ref,0),
            {error,<<"Codex request interrupted or timed out">>};
        false ->
            case gen_server:wait_response(Ref,min(100,Remaining)) of
                {reply,Reply} -> Reply;
                {error,_} -> {error,?CLOSED};
                timeout -> await_reply(Ref,End,Stopped)
            end
    end.

notify(Pid,Method,Params) when is_binary(Method), is_map(Params) ->
    call(Pid,{send,#{<<"method">>=>Method,<<"params">>=>Params}},5000).

respond(Pid,Id,{ok,Result}) ->
    call(Pid,{send,#{<<"id">>=>Id,<<"result">>=>Result}},5000);
respond(Pid,Id,{error,Why}) when is_binary(Why) ->
    Error = #{<<"code">> => -32601,<<"message">>=>Why},
    call(Pid,{send,#{<<"id">>=>Id,<<"error">>=>Error}},5000).

stop(Pid) ->
    try gen_server:stop(Pid,normal,5000) catch exit:_ -> ok end.

call(Pid,Request,Timeout) ->
    try gen_server:call(Pid,Request,Timeout)
    catch
        exit:{timeout,_} -> {error,<<"Codex transport timed out">>};
        exit:_ -> {error,?CLOSED}
    end.

init({Owner,Cwd,Provider}) ->
    process_flag(trap_exit,true),
    process_flag(sensitive,true),
    try
        true = filename:pathtype(Cwd) =:= absolute andalso filelib:is_dir(Cwd),
        %% Never resolve binaries relative to the snapshot, or expose the
        %% parent VM's API keys, Git overrides, ERL_FLAGS or shell startup files.
        Path = string:join([P || P <- string:lexemes(os:getenv("PATH","/usr/bin:/bin"),":"),
                                filename:pathtype(P) =:= absolute],":"),
        Exe = executable(Path),
        Port = open_port({spawn_executable,Exe},
            [binary,use_stdio,exit_status,hide,{args,args(Provider)},
             {cd,unicode:characters_to_list(Cwd)},{env,env(Path)}]),
        {ok,#{port=>Port,owner=>Owner,monitor=>monitor(process,Owner),
              next=>1,pending=>#{},parts=>[],size=>0}}
    catch
        throw:{bad_executable,Why} -> {error,Why};
        error:_ -> {error,<<"Cannot launch Codex. Check the executable and snapshot directory.">>}
    end.

executable(Path) ->
    case os:getenv("ERM_CODEX_BIN","") of
        "" ->
            case os:find_executable("codex",Path) of
                false -> throw({bad_executable,<<"Install Codex or set ERM_CODEX_BIN to its absolute path.">>});
                Executable -> Executable
            end;
        [$/|_]=Absolute -> Absolute;
        _ -> throw({bad_executable,<<"ERM_CODEX_BIN must be an absolute path.">>})
    end.

env(Path) ->
    Keep = ["HOME","USER","LOGNAME","LANG","LC_ALL","LC_CTYPE","CODEX_HOME",
            "XDG_RUNTIME_DIR","XDG_CONFIG_HOME","XDG_DATA_HOME","XDG_STATE_HOME",
            "XDG_CACHE_HOME","DBUS_SESSION_BUS_ADDRESS","SSL_CERT_DIR","SSL_CERT_FILE"],
    [{"PATH",Path}|[{K,false} || {K,_} <- os:env(), K =/= "PATH", not lists:member(K,Keep)]].

%% These overrides do not mutate the login or on-disk configuration. CLI -c
%% splits dotted keys literally, so the :root etc. keys must be unquoted.
%% The owner also checks the effective configuration before starting work.
args(Provider) ->
    Config = ["model_provider=" ++ binary_to_list(iolist_to_binary(json:encode(Provider))),"web_search=\"disabled\"",
              "project_doc_max_bytes=0","approval_policy=\"never\"",
              "default_permissions=\"erm-snapshot\"",
              "permissions.erm-snapshot.extends=\":workspace\"",
              "permissions.erm-snapshot.filesystem.:root=\"deny\"",
              "permissions.erm-snapshot.filesystem.:minimal=\"read\"",
              "permissions.erm-snapshot.filesystem.:tmpdir=\"deny\"",
              "permissions.erm-snapshot.filesystem.:slash_tmp=\"deny\"",
              "permissions.erm-snapshot.network.enabled=false",
              "agents.enabled=false","features.multi_agent_v2=false",
              "features.apps=false","features.plugins=false","features.remote_plugin=false",
              "features.hooks=false","notify=[]","allow_login_shell=false",
              "features.shell_snapshot=false","features.skill_mcp_dependency_install=false",
              "features.memories=false","features.browser_use=false","features.in_app_browser=false",
              "features.computer_use=false","features.image_generation=false",
              "analytics.enabled=false","shell_environment_policy.inherit=\"none\"",
              "shell_environment_policy.set.PATH=\"/usr/bin:/bin\"",
              "shell_environment_policy.set.LANG=\"C.UTF-8\""],
    ["app-server","--listen","stdio://"|lists:append([["-c",C] || C <- Config])].

handle_call({request,Method,Params,Timeout},From,S=#{next:=Id,pending:=Pending})
        when map_size(Pending) < ?MAX_PENDING ->
    case send(S,#{<<"id">>=>Id,<<"method">>=>Method,<<"params">>=>Params}) of
        ok ->
            Ref = erlang:start_timer(Timeout,self(),Id),
            {noreply,S#{next:=Id+1,pending:=Pending#{Id=>{From,Ref}}}};
        Error -> {reply,Error,S}
    end;
handle_call({request,_,_,_},_,S) ->
    {reply,{error,<<"Too many outstanding Codex requests">>},S};
handle_call({send,Message},_,S) -> {reply,send(S,Message),S};
handle_call(_,_,S) -> {reply,{error,<<"Unsupported transport request">>},S}.

handle_cast(_,S) -> {noreply,S}.

send(#{port:=Port},Message) ->
    try
        Data = json:encode(Message),
        case iolist_size(Data) =< ?MAX_FRAME andalso port_command(Port,[Data,$\n],[nosuspend]) of
            true -> ok;
            false -> {error,<<"Codex input is too large or the server is busy">>}
        end
    catch error:_ -> {error,<<"Unable to send Codex message">>} end.

handle_info({Port,{data,Chunk}},S=#{port:=Port}) ->
    case frames(Chunk,S) of
        {ok,Next} -> {noreply,Next};
        {error,Why,Next} -> disconnected(Next,Why)
    end;
handle_info({Port,{exit_status,N}},S=#{port:=Port}) ->
    disconnected(S,<<"Codex App Server exited (status ",(integer_to_binary(N))/binary,")">>);
handle_info({'EXIT',Port,_},S=#{port:=Port}) -> disconnected(S,?CLOSED);
handle_info({'EXIT',Owner,_},S=#{owner:=Owner}) -> {stop,normal,S};
handle_info({'DOWN',M,process,_,_},S=#{monitor:=M}) -> {stop,normal,S};
handle_info({timeout,Ref,Id},S=#{pending:=Pending}) ->
    case maps:find(Id,Pending) of
        {ok,{From,Ref}} ->
            gen_server:reply(From,{error,<<"Codex request timed out">>}),
            {noreply,S#{pending:=maps:remove(Id,Pending)}};
        _ -> {noreply,S}
    end;
handle_info(_,S) -> {noreply,S}.

%% A port chunk can contain part of a UTF-8 sequence or many JSON records.
%% Accumulate slices and flatten each complete record exactly once.
frames(<<>>,S) -> {ok,S};
frames(Chunk,S=#{size:=Size,parts:=Parts}) ->
    case binary:match(Chunk,<<"\n">>) of
        nomatch when Size+byte_size(Chunk) =< ?MAX_FRAME ->
            {ok,S#{parts:=[Chunk|Parts],size:=Size+byte_size(Chunk)}};
        {N,1} when Size+N =< ?MAX_FRAME ->
            <<Tail:N/binary,$\n,Rest/binary>> = Chunk,
            Line = iolist_to_binary(lists:reverse([Tail|Parts])),
            Clean = S#{size:=0,parts:=[]},
            case decode(Line,Clean) of
                {ok,Next} -> frames(Rest,Next);
                {error,_,_}=Stop -> Stop;
                error -> {error,<<"Invalid Codex JSON-RPC frame">>,Clean}
            end;
        _ -> {error,<<"Codex JSON-RPC frame exceeds 32 MiB">>,S}
    end.

decode(<<>>,S) -> {ok,S};
decode(<<"\r">>,S) -> {ok,S};
decode(Line,S) ->
    try dispatch(json:decode(Line),S)
    catch error:_ -> error end.

%% Server request IDs and local request IDs occupy independent namespaces.
%% Stop processing the stream immediately. A queued completion or a
%% pending setup request must not outlive the authenticated connection.
dispatch(#{<<"method">>:=<<"account/updated">>,<<"params">>:=#{<<"authMode">>:=Mode}}=Msg,S)
  when not is_map_key(<<"id">>,Msg), Mode =/= <<"chatgpt">> ->
    {error,login_required,S};
dispatch(#{<<"method">>:=Method}=Msg,S=#{owner:=Owner}) when is_binary(Method) ->
    Params = maps:get(<<"params">>,Msg,#{}),
    case maps:find(<<"id">>,Msg) of
        {ok,Id} when is_binary(Id); is_integer(Id) -> Owner ! {codex_request,self(),Id,Method,Params};
        error -> Owner ! {codex_rpc,self(),Method,Params}
    end,
    {ok,S};
dispatch(#{<<"id">>:=Id,<<"error">>:=Error},S) ->
    Why = case login_required(Error) of true -> login_required; false -> diagnostic(Error) end,
    complete(Id,{error,Why},S);
dispatch(#{<<"id">>:=Id,<<"result">>:=Result},S) ->
    complete(Id,{ok,Result},S);
dispatch(_,_) -> error.

%% App Server can report the same failure in a JSON-RPC error, a turn
%% error or a notification. Never forward authentication diagnostics.
login_required(#{<<"code">>:=401}) -> true;
login_required(#{<<"httpStatusCode">>:=401}) -> true;
login_required(#{<<"codexErrorInfo">>:=<<"unauthorized">>}) -> true;
login_required(#{<<"codexErrorInfo">>:=Info}=Error) when is_map(Info) ->
    lists:any(fun login_required/1,maps:values(Info)) orelse
        login_required(maps:remove(<<"codexErrorInfo">>,Error));
login_required(#{<<"data">>:=Data}=Error) ->
    login_required(Data) orelse login_required(maps:remove(<<"data">>,Error));
login_required(Error) when is_map(Error) ->
    lists:any(fun(Key) ->
        case maps:get(Key,Error,null) of
            B when is_binary(B) ->
                re:run(B,<<"(http|status|response)[^0-9]{0,16}401\\b|401 unauthorized|"
                           "^unauthorized\\b|not (logged|signed) in|logged out|signed out|"
                           "codex login|log out and sign in|refresh[ _-]token|"
                           "(access token|session|authentication) (has )?expired|"
                           "(token|session)[_-](expired|revoked|invalidated)|"
                           "invalid[ _-]token|authentication required|login required">>,
                       [caseless,{capture,none}]) =:= match;
            _ -> false
        end
    end,[<<"message">>,<<"additionalDetails">>]);
login_required(_) -> false.

diagnostic(#{<<"message">>:=Message}) when is_binary(Message), byte_size(Message) =< 2048 ->
    re:replace(Message,<<"[\\x00-\\x1f\\x7f]">>,<<" ">>,[global,{return,binary}]);
diagnostic(_) -> <<"Codex rejected the request">>.

complete(Id,Result,S=#{pending:=Pending}) ->
    case maps:take(Id,Pending) of
        error -> {ok,S};  %% Late reply to a timed-out request.
        {{From,Ref},Rest} ->
            erlang:cancel_timer(Ref),
            gen_server:reply(From,Result),
            {ok,S#{pending:=Rest}}
    end.

disconnected(S=#{owner:=Owner},Why) ->
    Owner ! {codex_closed,self(),Why},
    {stop,normal,fail_pending(S,Why)}.

fail_pending(S=#{pending:=Pending},Why) ->
    maps:foreach(fun(_,{From,Ref}) ->
        erlang:cancel_timer(Ref),
        gen_server:reply(From,{error,Why})
    end,Pending),
    S#{pending:=#{}}.

terminate(_,S=#{port:=Port}) ->
    fail_pending(S,?CLOSED),
    %% The exit-status notification may arrive after the port has closed.
    try port_close(Port) catch error:badarg -> ok end,
    ok.
