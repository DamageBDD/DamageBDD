%% One bounded, serialized owner. Only an issued observation can advance it.
-module(ecai_merge_session).
-behaviour(gen_server).
-export([start_link/2,stop/1,next/2,forecast/1,status/1,observe/4]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-define(M,ecai_merge_learning).

start_link(Q,O)->
    try prepare(Q,O) of S->gen_server:start_link(?MODULE,S,[])
    catch error:_->{error,invalid_session} end.
stop(Pid)->gen_server:stop(Pid).
forecast(Pid)->gen_server:call(Pid,forecast,infinity).
status(Pid)->gen_server:call(Pid,status,infinity).
next(Pid,Eligible)->gen_server:call(Pid,{choose,Eligible},infinity).
observe(Pid,Eligible,R,T)->gen_server:call(Pid,{observe,Eligible,R,T},infinity).
init(S)->{ok,S}.
handle_call(forecast,_,#{forecast:=F}=S)->{reply,F,S};
handle_call(status,_,#{digest:=D,forecast:=F}=S)->{reply,{ok,D,ticket(F)},S};
handle_call({choose,_},_,#{forecast:=null}=S)->{reply,done,S};
handle_call({choose,Eligible},_,S)->
    try choose(S,Eligible) of
        {Reply,N}->{reply,Reply,N}
    catch error:_->{reply,{error,invalid_eligibility},S} end;
handle_call({observe,_,_,_},_,#{forecast:=null}=S)->{reply,{error,closed},S};
handle_call({observe,Eligible,R,T},_,#{pending:={Sorted,#{receipt:=R}=Issued,Phases}}=S)->
    try
        true=length(Eligible)=:=length(Sorted),Sorted=lists:sort(Eligible),
        {N,Log}=accept(S,Issued,T,Phases),
        {reply,{ok,Log},N}
    catch
        throw:held_overlap->{reply,{error,held_overlap},S};
        error:_->{reply,{error,invalid_observation},S}
    end;
handle_call({observe,_,_,_},_,S)->{reply,{error,invalid_receipt},S};
handle_call(_,_,S)->{reply,{error,bad_request},S}.
handle_cast(_,S)->{noreply,S}.
handle_info(_,S)->{noreply,S}.

pin(X)->ecai_runtime_learning:hash(X).
ticket(null)->null;
ticket(#{ticket:=T})->T.
word(T)->[X||[X,_,_,_]<-T].
normalize(M,Keys) when map_size(M)=:=length(Keys)->
    case lists:all(fun(K)->maps:is_key(K,M) end,Keys) of
        true->M;
        false->maps:from_list([{K,maps:get(atom_to_binary(K),M)}||K<-Keys])
    end.
profile([I,P]) when is_binary(P),byte_size(P)>0,byte_size(P)=<256 -> I.
overlap(W,Xs)->lists:any(fun([_,_,Y])->lists:prefix(W,Y) end,Xs).
prepare(Request,Options)->
    #{id:=Id,traces:=Ts,tests:=Xs}=Q=normalize(Request,[id,traces,tests]),
    #{bins:=Bs,loss:=L,mode:=Mode,profiles:=Profiles}=normalize(Options,[bins,loss,mode,profiles]),
    true=is_binary(Id) andalso byte_size(Id)>0 andalso byte_size(Id)=<256,
    true=lists:all(fun(C)->C>=33 andalso C=<126 end,binary_to_list(Id)),
    true=is_list(Ts) andalso length(Ts)=<128 andalso length(Xs)>0 andalso length(Xs)=<128,
    true=is_integer(L) andalso L>=2 andalso L=<64,
    true=Mode=:= <<"online">> orelse Mode=:= <<"raw">>,
    true=length(Bs)=<16 andalso length(Profiles)=:=length(Xs),
    Ps=lists:sort(Profiles),Bins=lists:sort(Bs),
    true=lists:all(fun([_,_,N])->is_integer(N) andalso N=<1000000 end,Bins),
    Bins=ecai_online_learning:update(Bins,-1,-1,0),
    Ids=lists:map(fun profile/1,Ps),Ids=[I||[I,_,_]<-Xs],
    true=length(Ts)+length(lists:usort([P||[_,P]<-Ps]))=<128,
    true=length(Xs)=:=length(lists:usort([W||[_,_,W]<-Xs])),
    M=?M:new(Ts,Xs),
    false=lists:any(fun(T)->overlap(word(T),Xs) end,Ts),
    build(Q,Ps,Bins,L,Mode,M,<<"reset">>).

build(#{id:=I,traces:=Ts,tests:=Xs}=Q,Ps,Bins,L,Mode,M,Chain)->
    {F,Fresh}=?M:forecast(Q,Bins,L,Mode,M),
    D=pin([<<"ecai.online.session/31">>,I,Ts,Xs,Ps,Bins,L,Mode,ticket(F),Chain]),
    #{request=>Q,profiles=>Ps,bins=>Bins,loss=>L,mode=>Mode,model=>Fresh,
      forecast=>F,digest=>D,pending=>none}.

choose(#{pending:={Sorted,Issued,Phases}}=S,Eligible)->
    case lists:sort(Eligible)=:=Sorted of
        true->{{ok,Issued,Phases},S};
        false->{{error,pending_observation},S}
    end;
choose(#{forecast:=#{ranking:=Order,predictions:=Preds,keys:=Keys,raw:=Raw,ticket:=F},
         digest:=D,bins:=Bs}=S,Eligible)->
    true=length(Eligible)>0 andalso length(Eligible)=<length(Order),
    Sorted=lists:usort(Eligible),true=length(Eligible)=:=length(Sorted),
    []=Sorted--Order,
    [Id|_]=[I||I<-Order,lists:member(I,Eligible)],
    R=pin([<<"ecai.online.execute/31">>,D,Sorted,Id]),
    [{P,K,Y}]=[{A,B,V}||{#{test:=I}=A,B,#{result:=V}}<-lists:zip3(Preds,Keys,Raw),I=:=Id],
    Prior=case [[W,N]||[J,W,N]<-Bs,J=:=K] of []->[0,0];[Pair]->Pair end,
    Issued=#{id=>Id,receipt=>R,before=>D,forecast=>F,remaining=>length(Preds),
             prediction=>P,bin=>K,rawResult=>Y,prior=>Prior},
    Phases=?M:phases(maps:get(trace,P)),
    {{ok,Issued,Phases},S#{pending:={Sorted,Issued,Phases}}}.

accept(#{request:=#{tests:=Xs,traces:=Ts}=Q,profiles:=Ps,bins:=Bs,
         loss:=L,mode:=Mode,model:=M},
       #{id:=Id,bin:=K,receipt:=R,rawResult:=Y},T,Phases)->
    [[_,_,W]]=[X||[I,_,_]=X<-Xs,I=:=Id],
    true=length(T)>0 andalso length(T)=<length(W),
    Inputs=word(T),true=lists:prefix(Inputs,W),
    case overlap(Inputs,[X||[J,_,_]=X<-Xs,J=/=Id]) of
        true->throw(held_overlap);
        false->ok
    end,
    [[_,Profile]]=[P||[J,_]=P<-Ps,J=:=Id],
    Ps1=[P||[_,A]=P<-Ps,A=/=Profile],
    Keep=maps:from_keys([J||[J,_]<-Ps1],true),
    Q1=Q#{tests=>[X||[J,_,_]=X<-Xs,is_map_key(J,Keep)],traces=>Ts++[T]},
    M1=?M:insert(T,M),
    [_,_,_,Actual]=lists:last(T),
    Bins=ecai_online_learning:update(Bs,K,Y,Actual),
    N=build(Q1,Ps1,Bins,L,Mode,M1,pin([<<"ecai.online.observed/31">>,R,T])),
    #{digest:=D,forecast:=F,model:=#{stats:=Stats}}=N,
    {N,[D,ticket(F),Stats,Phases]}.
