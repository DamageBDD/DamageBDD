%% Online endpoint calibration and deterministic prediction.
%% The host scores the current prediction before submitting an observation.
-module(ecai_online_learning).
-export([forecast/4, update/4, relations/1]).

pin(X) -> ecai_runtime_learning:hash(X).
normalize(#{id:=_,traces:=_,tests:=_}=Q) when map_size(Q)=:=3 -> Q;
normalize(#{<<"id">>:=Id,<<"traces">>:=T,<<"tests">>:=Xs}=Q) when map_size(Q)=:=3 ->
    #{id=>Id,traces=>T,tests=>Xs}.

bins([],_,A) -> A;
bins([[K,W,N]|Xs],Prev,A) when is_integer(K),K>Prev,K<16,is_integer(W),
                                 is_integer(N),W>=0,N>=W,N=<2000000 ->
    bins(Xs,K,A#{K=>{W,N}}).

%% The only sample used to update a bin is the raw endpoint proposed
%% immediately before executing that same test, even if it was withheld.
update(Bins,K,Raw,Y) when is_integer(Y),Y>=0,Y=<9007199254740991 ->
    Counts=bins(Bins,-1,#{}),
    case {K,Raw} of
        {-1,-1} -> Bins;
        _ when is_integer(K),K>=0,K<16,is_integer(Raw),Raw>=0,Raw=<9007199254740991 ->
            {W,N}=maps:get(K,Counts,{0,0}),true=N<2000000,
            V=case Y=:=Raw of true->0;false->1 end,
            lists:sort([[K,W+V,N+1]|[X||[J,_,_]=X<-Bins,J=/=K]])
    end.

%% Four flags, identical to Track 30. Pre-index once per refresh.
index(Traces) ->
    lists:foldl(fun(T,Acc)->extend(T,1,none,Acc) end,#{},Traces).
extend([],_,_,A) -> A;
extend([[Sym,_,_,End]=Row|Tail],I,Prev,A) ->
    M=case End<0 of
        true -> A#{{mixed,Sym}=>true};
        false -> A#{{depth,I,Row}=>true,{pair,Prev,Row}=>true}
    end,
    extend(Tail,I+1,Row,M).

bit(true,X)->X;
bit(false,_)->0.
key(#{result:=-1},_,_)-> -1;
key(#{trace:=T},Word,M)->
    [Last|Rev]=lists:reverse(T),N=length(T),
    bit(N<length(Word),1)+bit(maps:is_key({depth,N,Last},M),2)+
    bit(Rev=/=[] andalso maps:is_key({pair,hd(Rev),Last},M),4)+
    bit(maps:is_key({mixed,hd(Last)},M),8).

mask(#{result:=-1}=P,_,_,_,_)->P;
mask(P,_,_,_,<<"raw">>)->P;
mask(P,K,M,L,<<"online">>)->
    {W,N}=maps:get(K,M,{0,0}),
    case (W+1)*L<N+2 of
        true->P;
        false->P#{score=>1,result=>-1,status=><<"unknown">>,trace=>[],features=>[0,0,0]}
    end.

forecast(Request,Bins,Loss,Mode) ->
    try
        true=Mode=:= <<"online">> orelse Mode=:= <<"raw">>,
        true=is_integer(Loss) andalso Loss>=2 andalso Loss=<64,
        #{tests:=Xs,traces:=Ts}=Q=normalize(Request),
        true=length(Ts)=<128 andalso length(Xs)=<128,
        true=lists:all(fun(T)->length(T)=<64 end,Ts),
        true=lists:all(fun([_,_,Word])->length(Word)=<64 end,Xs),
        Counts=bins(Bins,-1,#{}),
        {ok,#{predictions:=Raw,ticket:=RawTicket}}=ecai_trace_inference:predict(Q),
        Idx=index(Ts),
        Keys=[key(P,Word,Idx)||{P,[_,_,Word]}<-lists:zip(Raw,Xs)],
        Preds=[mask(P,K,Counts,Loss,Mode)||{P,K}<-lists:zip(Raw,Keys)],
        Ranking=[I||{_,_,I}<-lists:sort([{-S,pin([<<"ecai.tie/20">>,I]),I}
                         ||#{test:=I,score:=S}<-Preds])],
        Ticket=pin([<<"ecai.online/31">>,RawTicket,Bins,Loss,Mode,Keys,
                    [S||#{score:=S}<-Preds],Ranking]),
        {ok,#{ticket=>Ticket,raw=>Raw,keys=>Keys,predictions=>Preds,ranking=>Ranking}}
    catch error:_-> {error,invalid_forecast}
    end.

relations(#{ticket:=Ticket,predictions:=Ps,ranking:=Order,keys:=Keys}) ->
    Pos=maps:from_list([{I,N}||{N,I}<-lists:enumerate(Order)]),
    [begin
        {ok,R}=ecai_relation:new({suite,I},online_trace_priority,{Ticket,maps:get(I,Pos)}),
        ecai_relation:with_proof(R,#{version=><<"ecai.online/31">>,authority=>advisory,
                  prediction=>P,ticket=>Ticket,evidence_bin=>K})
     end||{#{test:=I}=P,K}<-lists:zip(Ps,Keys)].
