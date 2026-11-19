%% Offline deterministic exchange fixture. NEVER loads the real adapter or credentials.
-module(damage_mm_fake_exchange).
-behaviour(gen_server).
-export([start_link/0,stop/0,set/2,events/0,credentials/0,snapshot/1,market/2,
         active/2,order/2,place/2,cancel/2,inject/1,fixture_market/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,code_change/3]).
start_link()->gen_server:start_link({local,?MODULE},?MODULE,[],[]).
stop()->gen_server:stop(?MODULE).
set(K,V)->gen_server:call(?MODULE,{set,K,V}).
events()->gen_server:call(?MODULE,events).
inject(O)->gen_server:call(?MODULE,{inject,O}).
credentials()->fixture_credentials.
snapshot(_)->call(snapshot).
market(_,_) ->
    M=call(market),
    timer:sleep(maps:get(delay,M,0)),
    M#{fetched_mono=>erlang:monotonic_time(millisecond)-maps:get(age,M,0)}.
active(_,S)->call({active,S}).
order(_,Id)->call({order,Id}).
place(_,O)->call({place,O}).
cancel(_,O)->call({cancel,O}).
call(M)->case gen_server:call(?MODULE,M) of {fixture_error,E}->error(E); V->V end.
init([])->{ok,#{orders=>#{},events=>[],mode=>normal,cancel_mode=>normal,
               uid=><<"42">>,base=>damage_mm_math:dec(10000),quote=>damage_mm_math:dec(100),
               market=>fixture_market(),fail_snapshot=>false}}.
fixture_market()->
    D=fun damage_mm_math:dec/1,
    #{symbol=><<"DAMAGEUSDT">>,bid=>D(<<"0.00139">>),ask=>D(<<"0.064">>),
      bids=>[{D(<<"0.00139">>),D(100000)}],asks=>[{D(<<"0.064">>),D(100000)}],
      rules=>#{tick=>D(<<"0.00001">>),lot=>D(<<"0.01">>),min_price=>D(<<"0.00001">>),
               min_qty=>D(1),fee=>0,base=><<"DAMAGE">>,quote=><<"USDT">>}}.
handle_call({set,K,V},_,S)->{reply,ok,S#{K=>V}};
handle_call(events,_,S)->{reply,lists:reverse(maps:get(events,S)),S};
handle_call({inject,O},_,S)->{reply,ok,S#{orders=>(maps:get(orders,S))#{maps:get(client_id,O)=>O}}};
handle_call(snapshot,_,#{fail_snapshot:=true}=S)->{reply,{fixture_error,snapshot_unavailable},S};
handle_call(snapshot,_,S)->
    Os=[O||O<-maps:values(maps:get(orders,S)),damage_mm_plan:open(O)],
    FB=lists:sum([maps:get(remaining,O)||O<-Os,maps:get(side,O)=:= <<"SELL">>]),
    FQ=lists:sum([damage_mm_math:mul(maps:get(price,O),maps:get(remaining,O))||O<-Os,
                  maps:get(side,O)=:= <<"BUY">>]),
    {reply,#{uid=>maps:get(uid,S),balances=>#{
        maps:get(base_currency,S,<<"DAMAGE">>)=>#{available=>max(0,maps:get(base,S)-FB),frozen=>FB},
        <<"USDT">>=>#{available=>max(0,maps:get(quote,S)-FQ),frozen=>FQ}}},S};
handle_call(market,_,S)->{reply,maps:get(market,S),S};
handle_call({active,Sym},_,S)->
    {reply,[O||O<-maps:values(maps:get(orders,S)),maps:get(symbol,O)=:=Sym,damage_mm_plan:open(O)],S};
handle_call({order,Id},_,S)->{reply,maps:get(Id,maps:get(orders,S),unknown),S};
handle_call({place,O0},_,S)->
    Id=maps:get(client_id,O0),
    O=O0#{order_id=>Id,remaining=>maps:get(quantity,O0),filled=>0,status=><<"SUBMITTED">>},
    E=[{place,Id}|maps:get(events,S)],
    case maps:get(mode,S) of
        reject->{reply,{rejected,<<"101040502">>},S#{events=>E}};
        invisible_timeout->{reply,{unknown,timeout},S#{events=>E}};
        Mode->
            New=S#{orders=>(maps:get(orders,S))#{Id=>O},events=>E},
            Reply=case Mode of accept_timeout->{unknown,timeout}; _->{ok,Id} end,
            {reply,Reply,New}
    end;
handle_call({cancel,O},_,S)->
    Id=maps:get(client_id,O),E=[{cancel,Id}|maps:get(events,S)],
    New=case {maps:get(cancel_mode,S),maps:find(Id,maps:get(orders,S))} of
        {normal,{ok,Old}}->S#{orders=>(maps:get(orders,S))#{Id=>Old#{status=><<"CANCELED">>,remaining=>0}}};
        _->S
    end,
    {reply,ok,New#{events=>E}};
handle_call(_,_,S)->{reply,{fixture_error,unexpected_call},S}.
handle_cast(_,S)->{noreply,S}.
handle_info(_,S)->{noreply,S}.
terminate(_,_) -> ok.
code_change(_,S,_) -> {ok,S}.
