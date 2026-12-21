%% Offline identification of a bounded Mealy machine from reset episodes.
%% Inputs are exogenous stimulus IDs. A result of -1 means execution continues.
%% Initial state 0 doubles as the reset target of every terminal transition.
-module(ecai_trace_inference).
-export([predict/1,verify/2,relations/1,features/1,witnesses/1]).
-define(V, <<"ecai.infer/27">>).

pin(X)->ecai_runtime_learning:hash(X).
int(X)->is_integer(X) andalso abs(X)=<9007199254740991.
token(X)->is_binary(X) andalso byte_size(X)>0 andalso byte_size(X)=<256 andalso ascii(X).
ascii(<<>>)->true;
ascii(<<C,B/binary>>) when C>=33,C=<126->ascii(B);
ascii(_)->false.

unpack(#{id:=I,traces:=R,tests:=T}=Q) when map_size(Q)=:=3->{I,R,T};
unpack(#{<<"id">>:=I,<<"traces">>:=R,<<"tests">>:=T}=Q) when map_size(Q)=:=3->{I,R,T}.

test([I,R,W]) when length(W)>0,length(W)=<4096->
    true=token(I) andalso int(R) andalso R>=0 andalso lists:all(fun int/1,W),I.
effect([<<"write">>,K,A,B])->token(K) andalso int(A) andalso int(B);
effect([Op,K])->(Op=:= <<"raise">> orelse Op=:= <<"catch_event">>) andalso int(K).

%% Never predict a path that rewrites a different old value after state merging.
advance([],Env)->Env;
advance([[<<"write">>,K,A,B]|Es],Env)->
    case maps:get(K,Env,A) of
        A->advance(Es,Env#{K=>B});
        _->conflict
    end;
advance([_|Es],Env)->advance(Es,Env).

episode([[I,A,Es,R]|Rows],Env) when length(Es)=<128->
    true=int(I) andalso token(A) andalso int(R) andalso lists:all(fun effect/1,Es),
    Env2=advance(Es,Env),true=is_map(Env2),
    case Rows of
        []->true=R>=0,[I];
        _->-1=R,[I|episode(Rows,Env2)]
    end.
word(Rows) when length(Rows)=<256->episode(Rows,#{}).

%% Count matches by exception code, additional attempts under one action
%% token and reversals of the last nontrivial net write to the same key.
%% These are observational features. Success depends on the caller's contract.
features(T)->
    Rows=witnesses(T),
    [length([true||[Kind|_]<-Rows,Kind=:=K])
       ||K<-[<<"caught">>,<<"repeat">>,<<"inverse">>]].

%% Positions refer to the supplied episode. Both step and effect are 1-based.
witnesses(T)->witnesses(T,1,#{},#{},#{},[]).
witnesses([],_,_,_,_,Acc)->lists:reverse(Acc);
witnesses([[_,A,Es,_]|Rest],I,Actions,Pending,Writes,Acc)->
    B=case maps:find(A,Actions) of
        error->Acc;
        {ok,J}->[[<<"repeat">>,A,J,I]|Acc]
    end,
    {P,C,Step}=lists:foldl(fun(E,S)->feature(I,E,S) end,
         {Pending,B,#{}},lists:enumerate(Es)),
    {W,D}=lists:foldl(fun(E,S)->inverse(I,E,S) end,
         {Writes,C},lists:sort(maps:to_list(Step))),
    witnesses(Rest,I+1,Actions#{A=>I},P,W,D).
feature(I,{J,[<<"raise">>,K]},{P,C,S})->
    {P#{K=>[{I,J}|maps:get(K,P,[])]},C,S};
feature(I,{J,[<<"catch_event">>,K]},{P,C,S})->
    case maps:get(K,P,[]) of
        []->{P,C,S};
        [{X,Y}|Rest]->{P#{K:=Rest},[[<<"caught">>,K,X,Y,I,J]|C],S}
    end;
feature(_,{_,[<<"write">>,K,A,B]},{P,C,S})->
    {Old,_}=maps:get(K,S,{A,B}),{P,C,S#{K=>{Old,B}}}.
inverse(_,{_,{A,A}},Acc)->Acc;
inverse(I,{K,{A,B}},{W,U})->
    N=case maps:find(K,W) of
        {ok,{B,A,J}}->[[<<"inverse">>,K,B,A,J,I]|U];
        _->U
    end,
    {W#{K=>{A,B,I}},N}.

%% Sort by stimulus word before building the trie. Duplicate episodes do not
%% bias topology. Different outputs under one observed prefix are invalid.
trie(Traces)->
    lists:foldl(fun(T,Acc)->insert(T,0,Acc) end,{#{0=>#{}},#{0=>0}},Traces).
insert([],_,Acc)->Acc;
insert([[I,_,_,R]=Row|Rows],S,{G,D})->
    M=maps:get(S,G),
    case maps:find(I,M) of
        {ok,{Row,T}}->insert(Rows,T,{G,D});
        error when R>=0->{G#{S:=M#{I=>{Row,0}}},D};
        error->
            T=map_size(G),true=T<256,
            insert(Rows,T,{G#{S:=M#{I=>{Row,T}},T=>#{}},D#{T=>maps:get(S,D)+1}})
    end.

%% Higher shared transition support wins. Prefer a similar prefix depth on
%% ties. A proposed quotient must unify *all* induced successor pairs,
%% even on cycles. Immutable maps discard the entire attempt on conflict.
support([],_,N)->N;
support([{I,{Row,_}}|Rest],M,N)->
    case maps:find(I,M) of
        error->support(Rest,M,N);
        {ok,{Row,_}}->support(Rest,M,N+1);
        _->0
    end.
compress(G,D)->
    Entries=maps:to_list(G),
    Pairs=[{-N,abs(maps:get(A,D)-maps:get(B,D)),A,B}
           ||{A,M}<-Entries,{B,M2}<-Entries,A<B,
             N<-[support(maps:to_list(M),M2,0)],N>0],
    attempt(lists:sort(Pairs),G,D).
attempt([],G,_)->G;
attempt([{_,_,A,B}|Rest],G,D)->
    case merge([{A,B}],G,#{}) of
        conflict->attempt(Rest,G,D);
        New->compress(New,D)
    end.
root(S,P)->case maps:find(S,P) of error->S;{ok,T}->root(T,P) end.
merge([],G,P)->
    maps:map(fun(_,M)->maps:map(fun(_,{R,S})->{R,root(S,P)} end,M) end,G);
merge([{A,B}|Rest],G,P)->
    X=root(A,P),Y=root(B,P),
    case X=:=Y of
        true->merge(Rest,G,P);
        false->
            I=min(X,Y),J=max(X,Y),
            case union(maps:to_list(maps:get(J,G)),maps:get(I,G),Rest) of
                conflict->conflict;
                {M,More}->merge(More,maps:remove(J,G#{I:=M}),P#{J=>I})
            end
    end.
union([],M,Todo)->{M,Todo};
union([{I,{Row,T}=Edge}|Rest],M,Todo)->
    case maps:find(I,M) of
        error->union(Rest,M#{I=>Edge},Todo);
        {ok,{Row,T}}->union(Rest,M,Todo);
        {ok,{Row,U}}->union(Rest,M,[{T,U}|Todo]);
        _->conflict
    end.
edges(G)->
    Keys=lists:sort(maps:keys(G)),
    Seq=maps:from_list([{S,N}||{N,S}<-lists:enumerate(0,Keys)]),
    [[maps:get(S,Seq),I,A,Es,R,maps:get(T,Seq)]||S<-Keys,
            {I,{[I,A,Es,R],T}}<-lists:sort(maps:to_list(maps:get(S,G)))].

walk([],_,_,_,Rev)->{-1,lists:reverse(Rev)};
walk([I|Rest],S,G,E,Rev)->
    case maps:find(I,maps:get(S,G)) of
        error->{-1,lists:reverse(Rev)};
        {ok,{[I,_,Es,R]=Row,T}}->
            case advance(Es,E) of
                conflict->{-1,lists:reverse(Rev)};
                _ when R>=0->{R,lists:reverse([Row|Rev])};
                Next->walk(Rest,T,G,Next,[Row|Rev])
            end
    end.
forecast([I,Expected,W],G)->
    {R,T}=walk(W,0,G,#{},[]),
    {S,Status}=case R of
        -1->{1,<<"unknown">>};
        Expected->{0,<<"pass">>};
        _->{2,<<"fail">>}
    end,
    #{test=>I,score=>S,status=>Status,result=>R,trace=>T,features=>features(T)}.

predict(Q)->
    try
        {Id,Raw,Tests}=unpack(Q),
        true=token(Id) andalso length(Raw)=<4096 andalso length(Tests)>0 andalso length(Tests)=<10000,
        Pool=lists:map(fun test/1,Tests),Pool=lists:usort(Pool),
        Traces=[T||{_,T}<-lists:usort([{word(T),T}||T<-Raw])],
        {Trie,D}=trie(Traces),G=compress(Trie,D),Count=map_size(G),Edges=edges(G),
        Preds=[forecast(Test,G)||Test<-Tests],
        Wire=[[I,S,L,R,T,F]||#{test:=I,score:=S,status:=L,result:=R,trace:=T,features:=F}<-Preds],
        Ranking=[I||{_,_,I}<-lists:sort([{-S,pin([<<"ecai.tie/20">>,I]),I}||[I,S|_]<-Wire])],
        Ticket=pin([?V,Id,Traces,Tests,Count,Edges,Wire,Ranking]),
        {ok,#{id=>Id,ticket=>Ticket,states=>Count,edges=>Edges,ranking=>Ranking,predictions=>Preds}}
    catch error:_-> {error,invalid_prediction} end.
verify(Q,Ticket)->
    case predict(Q) of {ok,#{ticket:=Ticket}}->ok;_->{error,invalid_receipt} end.
relations(Q)->
    {ok,#{ticket:=Ticket,ranking:=Ranking,predictions:=Preds}}=predict(Q),
    Pos=maps:from_list([{T,N}||{N,T}<-lists:enumerate(Ranking)]),
    [begin
        {ok,R}=ecai_relation:new({suite,T},inferred_trace_priority,{Ticket,maps:get(T,Pos)}),
        ecai_relation:with_proof(R,#{version=>?V,authority=>advisory,ticket=>Ticket,prediction=>P})
    end||#{test:=T}=P<-Preds].
