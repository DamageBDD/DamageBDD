%% Exact angular ranges via three retrieval strategies. Native curve addresses
%% identify discrete angular bins; hashing itself does not preserve proximity.
-module(ecai_stellar_index).
-export([pairs/1, build/2, candidates/4, native_available/0, native_key/1, bin/1]).
-define(WIDTH, 0.25).
pairs(V)->
    D=ecai_stellar_attitude:degrees(), N=tuple_size(V),
    lists:sort([{A,I,J} || I<-lists:seq(1,N),J<-lists:seq(I+1,N),
        A<-[ecai_stellar_attitude:angle(element(I,V),element(J,V))], A>2*D,A<170*D]).
bin(A)->floor(A/(ecai_stellar_attitude:degrees()*?WIDTH)).
native_available()->try _=native_key(0),true catch _:_ ->false end.
native_key(B)->
    {X,Y,C}=ecai:hash_to_curve(<<"ECAI-STELLAR-ANGULAR-BIN-V1">>,<<B:32/signed-big>>),
    true=is_binary(X) andalso is_binary(Y) andalso is_integer(C),
    %% Include the original bin as a collision guard.
    {X,Y,C,B}.
build(Pairs,scan)->{scan,Pairs};
build(Pairs,sorted)->{sorted,list_to_tuple(Pairs)};
build(Pairs,native)->build(Pairs,{bucket,fun native_key/1});
build(Pairs,{bucket,Key})->
    Bins=lists:foldl(fun({A,_,_}=P,M)->B=bin(A),maps:update_with(B,fun(L)->[P|L] end,[P],M) end,#{},Pairs),
    {bucket,Key,maps:from_list([{Key(B),lists:reverse(L)}||{B,L}<-maps:to_list(Bins)])}.
candidates({scan,L},A,T,_)->
    {[P||{X,_,_}=P<-L,X>=A-T,X=<A+T],length(L),0};
candidates({sorted,V},A,T,_)->
    {Lo,C1}=lower(V,A-T,1,tuple_size(V)+1,0,false),
    {Hi,C2}=lower(V,A+T,Lo,tuple_size(V)+1,0,true),
    {[element(I,V)||I<-lists:seq(Lo,Hi-1)],C1+C2,0};
candidates({bucket,Key,M},A,T,_)->
    Bins=lists:seq(bin(A-T),bin(A+T)),
    L=lists:append([maps:get(Key(B),M,[])||B<-Bins]),
    {[P||{X,_,_}=P<-L,X>=A-T,X=<A+T],length(L),length(Bins)}.
lower(_,_,L,L,C,_)->{L,C};
lower(V,A,L,H,C,Upper)->
    M=(L+H) div 2, {X,_,_}=element(M,V),
    case X<A orelse (Upper andalso X=:=A) of
        true->lower(V,A,M+1,H,C+1,Upper);
        false->lower(V,A,L,M,C+1,Upper)
    end.
