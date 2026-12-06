%% Public, bounded, synthetic-only service. No external feeds or execution hooks.
-module(ecai_flight_service).
-behaviour(gen_server).
-export([start_link/0,child_specs/0,demo/0,plan/2,verify/2]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,code_change/3]).
start_link()->gen_server:start_link({local,?MODULE},?MODULE,[],[]).
child_specs()->case application:get_env(ecai,flight_demo_enabled,true) of
    true->[#{id=>?MODULE,start=>{?MODULE,start_link,[]},restart=>permanent,
             shutdown=>5000,type=>worker,modules=>[?MODULE]}] ++
             ecai_flight_traffic:child_specs();_->[] end.
demo()->call(demo).
plan(Peer,Options)->call({plan,Peer,Options}).
verify(Peer,Receipt)->call({verify,Peer,Receipt}).
call(Message)->try gen_server:call(?MODULE,Message,5000)
    catch exit:_->{error,flight_service_unavailable} end.
init([])->
    F=ecai_flight_fixture:get(),Mode=ecai_flight_identity:mode(),
    I=ecai_flight_router:build_index(F,Mode),
    {ok,#{fixture=>F,index=>I,cache=>#{},order=>[],epoch=>epoch(),total=>0,peers=>#{}}}.
handle_call(demo,_From,S)->
    Mode=maps:get(mode,maps:get(index,S)),
    {reply,{ok,#{<<"fixture">>=>maps:get(fixture,S),<<"index_mode">>=>atom_to_binary(Mode,utf8),
        <<"live_tracking">>=>false,<<"dispatch_enabled">>=>false}},S};
handle_call({Action,Peer,Input},_From,S0) when Action=:=plan;Action=:=verify ->
    case admit(Peer,S0) of
        {error,S1}->{reply,{error,rate_limited},S1};
        {ok,S1}->
            Start=erlang:monotonic_time(microsecond),
            try execute(Action,Input,S1) of
                {{ok,R},S2}->
                    Elapsed=erlang:monotonic_time(microsecond)-Start,
                    {reply,{ok,R#{<<"engine_microseconds">>=>Elapsed}},S2};
                {Error,S2}->{reply,Error,S2}
            catch _:_->{reply,{error,flight_evaluation_failed},S1} end
    end;
handle_call(_,_,S)->{reply,{error,bad_request},S}.
execute(verify,Receipt,S)->
    {ecai_flight_router:verify(Receipt,maps:get(fixture,S),maps:get(index,S)),S};
execute(plan,Input,S)->
    F=maps:get(fixture,S),
    case ecai_flight_router:normalize(Input,F) of
        {error,_}=Error->{Error,S};
        {ok,O}->
            Key=ecai_flight_identity:digest([maps:get(<<"revision">>,F),O]),
            case maps:find(Key,maps:get(cache,S)) of
                {ok,R}->{{ok,R#{<<"cache_hit">>=>true}},S};
                error->
                    case ecai_flight_router:plan(O,F,maps:get(index,S)) of
                        {ok,R}->
                            Cache0=maps:put(Key,R,maps:get(cache,S)),Order0=maps:get(order,S)++[Key],
                            {Cache,Order}=case length(Order0)>64 of
                                true->[Drop|Rest]=Order0,{maps:remove(Drop,Cache0),Rest};
                                false->{Cache0,Order0} end,
                            {{ok,R#{<<"cache_hit">>=>false}},S#{cache=>Cache,order=>Order}};
                        Error->{Error,S}
                    end
            end
    end.
epoch()->erlang:monotonic_time(second) div 60.
admit(Peer,S0)->
    Now=epoch(),S=case maps:get(epoch,S0)=:=Now of true->S0;
        false->S0#{epoch=>Now,total=>0,peers=>#{}} end,
    Peers=maps:get(peers,S),Count=maps:get(Peer,Peers,0),Total=maps:get(total,S),
    %% Socket peer only, not spoofable X-Forwarded-For. Deploy an edge rate limit
    %% as well; the node-wide cap intentionally bounds NAT/proxy traffic too.
    case Total<120 andalso Count<60 andalso (map_size(Peers)<128 orelse maps:is_key(Peer,Peers)) of
        true->{ok,S#{total=>Total+1,peers=>maps:put(Peer,Count+1,Peers)}};
        false->{error,S}
    end.
handle_cast(_,S)->{noreply,S}.
handle_info(_,S)->{noreply,S}.
terminate(_,_) -> ok.
code_change(_,S,_)->{ok,S}.
