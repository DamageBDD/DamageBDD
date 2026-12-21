%% Track 33. Incremental deterministic state merging with Track 31 wire parity.
%% Prefix words order exactly like the depth-first IDs assigned by a sorted
%% trie traversal. No ID changes when an earlier word arrives.
-module(ecai_merge_learning).
-export([new/2,insert/2,forecast/5,phases/1,relations/1]).

pin(X) -> ecai_runtime_learning:hash(X).
int(X) -> is_integer(X) andalso abs(X)=<9007199254740991.
token(X) -> is_binary(X) andalso byte_size(X)>0 andalso byte_size(X)=<256
            andalso lists:all(fun(C)->C>=33 andalso C=<126 end,binary_to_list(X)).
test([I,R,W]) when is_list(W),length(W)>0,length(W)=<64 ->
    true=token(I) andalso int(R) andalso R>=0 andalso lists:all(fun int/1,W),I.
effect([<<"write">>,K,A,B])->token(K) andalso int(A) andalso int(B);
effect([Op,K])->(Op=:= <<"raise">> orelse Op=:= <<"catch_event">>) andalso int(K).
advance([],Env)->Env;
advance([[<<"write">>,K,A,B]|Es],Env)->
    case maps:get(K,Env,A) of
        A->advance(Es,Env#{K=>B});
        _->conflict
    end;
advance([_|Es],Env)->advance(Es,Env).

new(Ts,Tests)->
    Ids=lists:map(fun test/1,Tests),Ids=lists:usort(Ids),
    Ties=maps:from_list([{I,pin([<<"ecai.tie/20">>,I])}||I<-Ids]),
    M=#{g=>#{[]=>#{}},ranked=>[],memo=>#{},evidence=>#{},episodes=>#{},paths=>#{},ties=>Ties},
    fit(Ts,M).
insert(T,M)->fit([T],M).

fit(Ts,#{g:=G,ranked:=Pairs,memo:=Memo,evidence:=E,episodes:=Archive}=M)->
    {Base,Touched,Ev,Corpus}=lists:foldl(fun(T,{G0,C0,E0,A0})->
        true=is_list(T) andalso length(T)>0 andalso length(T)=<64,
        {G1,C1,E1}=extend(T,[],1,none,#{},G0,C0,E0),
        {G1,C1,E1,A0#{[I||[I,_,_,_]<-T]=>T}}
    end,{G,#{},E,Archive},Ts),
    {Ranked,N}=repair(Pairs,Base,Touched),
    {Quotient,Fresh,Stats}=compress(Base,Ranked,#{},Memo,#{},0,0,N),
    M#{g:=Base,ranked:=Ranked,memo:=Fresh,evidence:=Ev,episodes:=Corpus,
       machine=>Quotient,stats=>Stats#{added=>map_size(Base)-map_size(G),
                                    states=>map_size(Quotient),dirty=>0}}.

extend([[I,Act,Es,R]=Row|Rest],S,D,Prev,Env,G,C,E)->
    true=int(I) andalso token(Act) andalso int(R) andalso is_list(Es)
           andalso length(Es)=<128 andalso lists:all(fun effect/1,Es),
    Next=advance(Es,Env),true=is_map(Next),
    A=maps:get(S,G),
    {T,H,K}=case maps:find(I,A) of
        {ok,{Row,Target}}->{Target,G,C};
        error when R>=0->{[],G#{S:=A#{I=>{Row,[]}}},C#{S=>true}};
        error->U=S++[I],true=map_size(G)<256,
               {U,G#{S:=A#{I=>{Row,U}},U=>#{}},C#{S=>true,U=>true}}
    end,
    case Rest of
        []->true=R>=0,{H,K,E#{{depth,D,Row}=>true,{pair,Prev,Row}=>true}};
        _->-1=R,extend(Rest,T,D+1,Row,Next,H,K,E#{{mixed,I}=>true})
    end.

%% Candidate support depends only on output rows. Target equivalence is
%% checked recursively at selection. Unaffected pairs retain their priority.
support([],_,N)->N;
support([{I,{Row,_}}|Xs],B,N)->
    case maps:find(I,B) of
        error->support(Xs,B,N);
        {ok,{Row,_}}->support(Xs,B,N+1);
        _->0
    end.
repair(Old,G,Changed)->
    Keep=[P||{_,_,X,Y}=P<-Old,not is_map_key(X,Changed),not is_map_key(Y,Changed)],
    Nodes=maps:to_list(G),
    {New,N}=lists:foldl(fun(X,Acc)->
        case maps:find(X,G) of
            error->Acc;
            {ok,Out}->
                List=maps:to_list(Out),
                lists:foldl(fun({Y,_},A) when Y=:=X;Y<X,is_map_key(Y,Changed)->A;
                   ({Y,Other},{L,C})->
                      case support(List,Other,0) of
                          0->{L,C+1};
                          V->{[{-V,abs(length(X)-length(Y)),min(X,Y),max(X,Y)}|L],C+1}
                      end
                end,Acc,Nodes)
        end
    end,{[],0},maps:keys(Changed)),
    {lists:merge(Keep,lists:sort(New)),N}.

%% A patch records all consumed representative rows and their resolved
%% successor dependencies. Changed winners and changed successor redirects
%% must be reconsidered, even if the immediate pair scores stayed identical.
compress(G,Pairs,P,Old,New,Reuse,Attempts,Checks)->
    case select(Pairs,G,P,Old,Attempts) of
        {stop,A}->
            Final=maps:map(fun(_,M)->maps:map(fun(_,{R,S})->{R,root(S,P)} end,M) end,G),
            {Final,New,#{merged=>map_size(New),reused=>Reuse,attempts=>A,checks=>Checks}};
        {Key,{Before,_,After,Delta}=Patch,Hit,A}->
            G1=maps:merge(maps:without(maps:keys(Delta),G),After),
            {Pairs1,N}=repair(Pairs,G1,Before),
            compress(G1,Pairs1,maps:merge(P,Delta),Old,New#{Key=>Patch},Reuse+Hit,A,Checks+N)
    end.
select([],_,_,_,N)->{stop,N};
select([{_,_,A,B}|Rest],G,P,Old,N)->
    K={A,B},
    case cached(maps:find(K,Old),G,P) of
        {ok,Patch}->{K,Patch,1,N};
        miss->
            case unify([K],G,P,#{},#{}) of
                conflict->select(Rest,G,P,Old,N+1);
                {Out,Delta,Changed}->
                    Ids=maps:keys(Changed),Prev=maps:with(Ids,G),
                    {K,{Prev,deps(Prev,P),maps:with(Ids,Out),Delta},0,N+1}
            end
    end.
cached(error,_,_)->miss;
cached({ok,{Prev,Refs,_,_}=Patch},G,P)->
    case maps:with(maps:keys(Prev),G)=:=Prev andalso
         lists:all(fun({T,R})->root(T,P)=:=R end,Refs) of
        true->{ok,Patch};
        false->miss
    end.
deps(M,P)->lists:usort([{T,root(T,P)}||Out<-maps:values(M),{_,T}<-maps:values(Out)]).
root(S,P)->case maps:find(S,P) of error->S;{ok,T}->root(T,P) end.
unify([],G,_,Delta,Changed)->{G,Delta,Changed};
unify([{A,B}|Todo],G,P,Delta,C)->
    X=root(A,P),Y=root(B,P),
    case X=:=Y of
        true->unify(Todo,G,P,Delta,C);
        false->
            I=min(X,Y),J=max(X,Y),
            case union(maps:to_list(maps:get(J,G)),maps:get(I,G),Todo) of
                conflict->conflict;
                {M,More}->unify(More,maps:remove(J,G#{I:=M}),P#{J=>I},
                                 Delta#{J=>I},C#{I=>true,J=>true})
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

%% Track misses as well as hits. An edge appearing at a previous miss
%% invalidates that path. Identical transitions leave write state identical.
valid([],_) -> true;
valid([{S,I,Edge}|Rest],G)->
    case maps:find(S,G) of
        {ok,M}->maps:get(I,M,absent)=:=Edge andalso valid(Rest,G);
        error->false
    end.
walk([],_,_,_,Rev,Deps)->{-1,lists:reverse(Rev),Deps};
walk([I|Rest],S,G,Env,Rev,Deps)->
    Edge=maps:get(I,maps:get(S,G),absent),K=[{S,I,Edge}|Deps],
    case Edge of
        absent->{-1,lists:reverse(Rev),K};
        {[I,_,Es,R]=Row,T}->
            case advance(Es,Env) of
                conflict->{-1,lists:reverse(Rev),K};
                _ when R>=0->{R,lists:reverse([Row|Rev]),K};
                Next->walk(Rest,T,G,Next,[Row|Rev],K)
            end
    end.
raw([I,Ref,W],G)->
    {R,T,Deps}=walk(W,[],G,#{},[],[]),
    {S,L}=case R of -1->{1,<<"unknown">>};Ref->{0,<<"pass">>};_->{2,<<"fail">>} end,
    F=ecai_trace_inference:features(T),
    {#{test=>I,score=>S,status=>L,result=>R,trace=>T,features=>F},[I,S,L,R,T,F],Deps}.

bit(true,N)->N;
bit(false,_)->0.
bucket(#{result:=-1},_,_)-> -1;
bucket(#{trace:=T},Word,M)->
    [Last|Rev]=lists:reverse(T),N=length(T),
    bit(N<length(Word),1)+bit(maps:is_key({depth,N,Last},M),2)+
    bit(Rev=/=[] andalso maps:is_key({pair,hd(Rev),Last},M),4)+
    bit(maps:is_key({mixed,hd(Last)},M),8).
mask(#{result:=-1}=P,_,_,_,_)->P;
mask(P,_,_,_,<<"raw">>)->P;
mask(P,K,B,L,<<"online">>)->
    {W,N}=maps:get(K,B,{0,0}),
    case (W+1)*L<N+2 of
        true->P;
        false->P#{score=>1,result=>-1,status=><<"unknown">>,trace=>[],features=>[0,0,0]}
    end.
order(Ps,Ties)->
    [I||{_,_,I}<-lists:sort([{-S,maps:get(I,Ties),I}||#{test:=I,score:=S}<-Ps])].
forecast(#{tests:=[]},_,_,_,M)->{null,M#{paths:=#{}}};
forecast(#{id:=Id,tests:=Xs},Bins,Loss,Mode,
         #{machine:=G,evidence:=Index,episodes:=Archive,ties:=Ties,paths:=Old,stats:=Stats}=M)->
    B=maps:from_list([{K,{W,N}}||[K,W,N]<-Bins]),
    {Rows,{Paths,N}}=lists:mapfoldl(fun([I,_,_]=X,{A,C})->
        Prior=maps:get(I,Old,none),
        case Prior=/=none andalso valid(element(3,Prior),G) of
            true->{Prior,{A#{I=>Prior},C}};
            false->V=raw(X,G),{V,{A#{I=>V},C+1}}
        end
    end,{#{},0},Xs),
    Raw=[Y||{Y,_,_}<-Rows],Wire=[Z||{_,Z,_}<-Rows],
    Ordered=[T||{_,T}<-lists:sort(maps:to_list(Archive))],
    H=pin([<<"ecai.infer/27">>,Id,Ordered,Xs,map_size(G),edges(G),Wire,order(Raw,Ties)]),
    Ks=[bucket(Y,W,Index)||{Y,[_,_,W]}<-lists:zip(Raw,Xs)],
    Ps=[mask(Y,K,B,Loss,Mode)||{Y,K}<-lists:zip(Raw,Ks)],
    Ranking=order(Ps,Ties),
    Ticket=pin([<<"ecai.online/31">>,H,Bins,Loss,Mode,Ks,[S||#{score:=S}<-Ps],Ranking]),
    {#{ticket=>Ticket,raw=>Raw,keys=>Ks,predictions=>Ps,ranking=>Ranking},
      M#{paths:=Paths,stats:=Stats#{dirty:=N}}}.

relations(F)->ecai_online_learning:relations(F).

%% A separate readout preserves the exact historical decision and receipt.
%% Reset edges close an epoch. The next action starts with fresh counters.
phases(T)->phases(T,1,0,#{},[]).
phases([],_,_,_,Acc)->lists:reverse(Acc);
phases([[I,A,Es,R]|Rest],J,E,C,Acc)->
    Attempt=maps:get(A,C,0)+1,
    Reset=lists:any(fun
        ([<<"write">>,K,From,0]) when From>0 ->
            lists:member(K,[<<"resume">>,<<"item">>,<<"listener">>,<<"monitor_failures">>]);
        (_)->false end,Es)
        orelse (R=:= -1 andalso I>=12 andalso I=<16 andalso
                lists:member(A,[<<"gtk_start">>,<<"gtk_ready">>,<<"registry">>,<<"runtime">>,<<"session">>])),
    Row=[J,A,E,Attempt,bit(Reset,1)],
    case Reset of
        true->phases(Rest,J+1,E+1,#{},[Row|Acc]);
        false->phases(Rest,J+1,E,C#{A=>Attempt},[Row|Acc])
    end.
