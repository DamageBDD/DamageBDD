%% Node-wide read-only observation cache. ECAI external-service configuration is
%% authoritative; no operating-system environment variables are read here.
-module(ecai_flight_traffic).
-behaviour(gen_server).
-export([start_link/0,start_link/1,child_specs/0,snapshot/0,status/0,reconfigure/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,code_change/3,format_status/1]).
-define(DATA_URL,"https://opensky-network.org/api/states/all").
-define(TOKEN_URL,"https://auth.opensky-network.org/auth/realms/opensky-network/protocol/openid-connect/token").
-define(MAX_BYTES,12582912).

start_link()->start_link(#{}).
%% Optional fetch_fun is a trusted Erlang test interface, not provider config.
start_link(Options)->gen_server:start_link({local,?MODULE},?MODULE,Options,[]).
child_specs()->[#{id=>?MODULE,start=>{?MODULE,start_link,[]},restart=>permanent,
    shutdown=>5000,type=>worker,modules=>[?MODULE]}].
snapshot()->try gen_server:call(?MODULE,snapshot,2000)
    catch exit:_->{ok,ecai_flight_traffic_data:public(undefined,service_unavailable,null,now_s())} end.
status()->try gen_server:call(?MODULE,status,2000)
    catch exit:_->{error,service_unavailable} end.
reconfigure()->gen_server:cast(?MODULE,reconfigure).
init(Options)->
    S=#{snapshot=>undefined,error=>starting,next=>null,timer=>undefined,tick=>undefined,
        worker=>undefined,token=>#{},epoch=>undefined,revision=>null,interval=>900,
        not_before=>erlang:monotonic_time(millisecond),last_attempt=>undefined,
        fetch_fun=>maps:get(fetch_fun,Options,fun fetch/3)},
    {ok,reset(ecai_external_services:flight_config(),S)}.
handle_call(snapshot,_,S)->
    C=ecai_external_services:flight_config(),Gate=maps:get(gate,C),
    R=case {Gate,maps:get(epoch,C)=:=maps:get(epoch,S)} of
        {enabled,true}->ecai_flight_traffic_data:public(maps:get(snapshot,S),maps:get(error,S),maps:get(next,S),now_s());
        {enabled,false}->ecai_flight_traffic_data:public(undefined,starting,null,now_s());
        _->ecai_flight_traffic_data:public(undefined,Gate,null,now_s())
    end,
    {reply,{ok,R},S};
handle_call(status,_,S)->
    C=ecai_external_services:flight_config(),Current=maps:get(epoch,C)=:=maps:get(epoch,S),
    Snapshot=case Current of true->maps:get(snapshot,S);false->undefined end,
    Gate=maps:get(gate,C),
    Error=case {Gate,Current} of {enabled,true}->maps:get(error,S);{enabled,false}->starting;_->Gate end,
    Reply=#{state=>Gate,config_revision=>maps:get(revision,C),
        applied_revision=>maps:get(revision,S),configuration_applied=>Current,
        error=>case Error of undefined->null;_->Error end,
        polling=>maps:get(worker,S)=/=undefined,next_poll_at=>maps:get(next,S),
        snapshot_time=>case Snapshot of undefined->null;_->maps:get(<<"time">>,Snapshot) end},
    {reply,{ok,Reply},S};
handle_call(_,_,S)->{reply,{error,bad_request},S}.
handle_cast(reconfigure,S)->{noreply,reset(ecai_external_services:flight_config(),S)};
handle_cast(_,S)->{noreply,S}.
handle_info({poll,Tick},#{tick:=Tick,worker:=undefined}=S)->
    C=ecai_external_services:flight_config(),
    case maps:get(epoch,C)=:=maps:get(epoch,S) of
        false->{noreply,reset(C,S)};
        true->case maps:get(gate,C) of
            enabled->
                case remaining(S)>0 of
                    true->{noreply,schedule(remaining(S),S)};
                    false->
                        Parent=self(),Ref=make_ref(),Token=maps:get(token,S),
                        Interval=maps:get(interval,S),Fetch=maps:get(fetch_fun,S),
                        {Pid,Mon}=spawn_monitor(fun()->
                            Result=try Fetch(Token,Interval,C) catch _:_->{error,provider_fetch_failed,Interval,#{}} end,
                            Parent!{traffic_result,Ref,Result}
                        end),
                        Watch=erlang:send_after(35000,self(),{worker_timeout,Ref}),
                        Now=erlang:monotonic_time(millisecond),
                        {noreply,S#{worker=>#{pid=>Pid,mon=>Mon,ref=>Ref,watch=>Watch},
                            next=>null,tick=>undefined,timer=>undefined,last_attempt=>Now,
                            not_before=>Now+Interval*1000}}
                end;
            Gate->{noreply,schedule(60000,S#{snapshot=>undefined,error=>Gate,token=>#{}})}
        end
    end;
handle_info({traffic_result,Ref,Result},#{worker:=#{ref:=Ref,mon:=Mon,watch:=Watch}}=S)->
    erlang:demonitor(Mon,[flush]),cancel(Watch),S1=S#{worker=>undefined},
    C=ecai_external_services:flight_config(),
    case {maps:get(epoch,C)=:=maps:get(epoch,S),maps:get(gate,C)} of
        {true,enabled}->
            case Result of
                {ok,Snapshot,Token}->{noreply,schedule(max(1,remaining(S1)),S1#{snapshot=>Snapshot,error=>undefined,token=>Token})};
                {error,Code,Delay,Token}->
                    Next=max(maps:get(not_before,S1),erlang:monotonic_time(millisecond)+Delay*1000),
                    S2=S1#{error=>Code,token=>Token,not_before=>Next},
                    {noreply,schedule(max(1,remaining(S2)),S2)}
            end;
        _->{noreply,reset(C,S1)}
    end;
handle_info({'DOWN',Mon,process,_,_},#{worker:=#{mon:=Mon,watch:=Watch}}=S)->
    cancel(Watch),S1=S#{worker=>undefined,error=>provider_worker_failed},
    {noreply,schedule(max(1000,remaining(S1)),S1)};
handle_info({worker_timeout,Ref},#{worker:=#{ref:=Ref,pid:=Pid,mon:=Mon}}=S)->
    erlang:demonitor(Mon,[flush]),exit(Pid,kill),
    S1=S#{worker=>undefined,error=>provider_timeout},
    {noreply,schedule(max(1000,remaining(S1)),S1)};
handle_info(_,S)->{noreply,S}.
terminate(_,S)->cancel(maps:get(timer,S)),stop_worker(S),ok.
code_change(_,S,_)->{ok,S}.
format_status(Status)->maps:map(fun
    (state,_)->redacted;(message,_)->redacted;(reason,_)->redacted;(log,_)->[];(_,V)->V end,Status).
reset(C,S)->
    cancel(maps:get(timer,S)),stop_worker(S),
    Interval=maps:get(<<"poll_seconds">>,maps:get(opensky,C)),
    Floor=case maps:get(last_attempt,S) of undefined->maps:get(not_before,S);T->max(maps:get(not_before,S),T+Interval*1000) end,
    Gate=maps:get(gate,C),
    S1=S#{epoch=>maps:get(epoch,C),revision=>maps:get(revision,C),interval=>Interval,
        not_before=>Floor,worker=>undefined,token=>#{},snapshot=>undefined,
        error=>case Gate of enabled->starting;_->Gate end,next=>null},
    %% Save/re-enable never bypasses the existing request cooldown/Retry-After.
    Delay=case Gate of enabled->max(1,remaining(S1));_->60000 end,
    schedule(Delay,S1).
stop_worker(S)->case maps:get(worker,S) of
    undefined->ok;
    #{pid:=Pid,mon:=Mon,watch:=Watch}->cancel(Watch),erlang:demonitor(Mon,[flush]),exit(Pid,kill),ok end.
remaining(S)->max(0,maps:get(not_before,S)-erlang:monotonic_time(millisecond)).
schedule(Milliseconds,S)->cancel(maps:get(timer,S)),Tick=make_ref(),
    S#{timer=>erlang:send_after(Milliseconds,self(),{poll,Tick}),tick=>Tick,
        next=>now_s()+((Milliseconds+999) div 1000)}.
cancel(undefined)->ok;cancel(Ref)->erlang:cancel_timer(Ref),ok.
now_s()->erlang:system_time(second).

fetch(Token0,Interval,Config)->
    {ok,_}=application:ensure_all_started(inets),
    {ok,_}=application:ensure_all_started(ssl),
    case auth(Token0,Interval,Config) of
        {error,_,_,_}=Error->Error;
        {ok,Headers,Token}->
            case maps:get(epoch,ecai_external_services:flight_config())=:=maps:get(epoch,Config) of
                false->{error,configuration_changed,Interval,#{}};
                true->case request(get,?DATA_URL,Headers,undefined,?MAX_BYTES,14000) of
                    {ok,200,_H,Body}->
                        try json:decode(Body) of
                            Object->case ecai_flight_traffic_data:normalize(Object,now_s()) of
                                {ok,Snapshot}->{ok,Snapshot,Token};
                                {error,Reason}->{error,Reason,Interval,Token}
                            end
                        catch _:_->{error,invalid_provider_json,Interval,Token} end;
                    {ok,401,_H,_}->{error,provider_authentication_failed,Interval,#{}};
                    {ok,403,_H,_}->{error,provider_access_denied,Interval,Token};
                    {ok,429,H,_}->{error,provider_rate_limited,ecai_flight_traffic_data:retry_after(H,max(Interval,3600)),Token};
                    {ok,_,H,_}->{error,provider_http_error,ecai_flight_traffic_data:retry_after(H,Interval),Token};
                    {error,Reason}->{error,Reason,Interval,Token}
                end
            end
    end.
auth(Token,Interval,Config)->
    case ecai_external_services:credentials(Config) of
        {error,Reason}->{error,Reason,Interval,#{}};
        {ok,anonymous}->{ok,[],#{}};
        {ok,{oauth2,Id,Secret}}->
            case maps:get(expires,Token,0)>now_s()+60 of
                true->{ok,[{"authorization","Bearer "++binary_to_list(maps:get(access,Token))}],Token};
                false->
                    Form=uri_string:compose_query([{"grant_type","client_credentials"},
                        {"client_id",unicode:characters_to_list(Id)},{"client_secret",unicode:characters_to_list(Secret)}]),
                    case request(post,?TOKEN_URL,[],Form,65536,10000) of
                        {ok,200,_,Body}->
                            try json:decode(Body) of
                                #{<<"access_token">>:=Access,<<"expires_in">>:=Expires}
                                        when is_binary(Access),byte_size(Access)>0,byte_size(Access)<16384,
                                             is_integer(Expires),Expires>60->
                                    case re:run(Access,<<"^[A-Za-z0-9._~+/-]+=*$">>,[{capture,none}]) of
                                        match->New=#{access=>Access,expires=>now_s()+min(Expires,3600)},
                                            {ok,[{"authorization","Bearer "++binary_to_list(Access)}],New};
                                        _->{error,invalid_provider_token,Interval,#{}}
                                    end;
                                _->{error,invalid_provider_token,Interval,#{}}
                            catch _:_->{error,invalid_provider_token,Interval,#{}} end;
                        {ok,429,H,_}->{error,provider_rate_limited,ecai_flight_traffic_data:retry_after(H,max(Interval,3600)),#{}};
                        _->{error,provider_authentication_failed,Interval,#{}}
                    end
            end
    end.

request(Method,URL,Headers,Body,MaxBytes,Timeout)->
    Host=maps:get(host,uri_string:parse(URL)),
    TLS=[{verify,verify_peer},{cacerts,public_key:cacerts_get()},
        {server_name_indication,Host},{depth,5},
        {customize_hostname_check,[{match_fun,public_key:pkix_verify_hostname_match_fun(https)}]}],
    H=[{"accept","application/json"},{"accept-encoding","identity"},
       {"user-agent","ECAI-Flight-Traffic/3.0 (read-only observation cache)"}|Headers],
    Req=case Method of get->{URL,H};post->{URL,H,"application/x-www-form-urlencoded",Body} end,
    HTTP=[{timeout,Timeout},{connect_timeout,4000},{autoredirect,false},{ssl,TLS}],
    case httpc:request(Method,Req,HTTP,[{sync,false},{stream,{self,once}},{body_format,binary}]) of
        {ok,Id}->
            Deadline=erlang:monotonic_time(millisecond)+Timeout+1000,
            collect(Id,undefined,[],[],0,MaxBytes,Deadline);
        _->{error,provider_connection_failed}
    end.
collect(Id,Pid,Headers,Parts,Size,Max,Deadline)->
    Left=max(0,Deadline-erlang:monotonic_time(millisecond)),
    receive
        {http,{Id,stream_start,H,Handler}}->
            case declared_too_large(H,Max) orelse compressed(H) orelse partial(H) of
                true->httpc:cancel_request(Id),{error,unsupported_provider_response};
                false->httpc:stream_next(Handler),collect(Id,Handler,H,Parts,Size,Max,Deadline)
            end;
        {http,{Id,stream,Bin}} when is_binary(Bin)->
            New=Size+byte_size(Bin),
            case New>Max of
                true->httpc:cancel_request(Id),{error,provider_response_too_large};
                false->httpc:stream_next(Pid),collect(Id,Pid,Headers,[Bin|Parts],New,Max,Deadline)
            end;
        {http,{Id,stream_end,_H}}->{ok,200,Headers,iolist_to_binary(lists:reverse(Parts))};
        {http,{Id,{{_,Code,_},H,Bin}}}->
            %% Non-200 errors are never decoded, persisted or exposed to clients.
            case byte_size(Bin)>Max of
                true->{error,provider_response_too_large};false->{ok,Code,H,Bin} end;
        {http,{Id,{error,_}}}->{error,provider_connection_failed}
    after Left->httpc:cancel_request(Id),{error,provider_timeout}
    end.
declared_too_large(H,Max)->
    case proplists:get_value("content-length",H) of
        undefined->false;V->try list_to_integer(V)>Max catch _:_ ->true end end.
compressed(H)->not lists:member(proplists:get_value("content-encoding",H,"identity"),["identity",""]).
partial(H)->proplists:is_defined("content-range",H).
