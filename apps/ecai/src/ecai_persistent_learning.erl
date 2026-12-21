%% One trusted local owner per file. Jobs commit atomically at finish/1.
%% Traces and risk evidence persist. Decoded machine internals never come from disk.
-module(ecai_persistent_learning).
-behaviour(gen_server).
-export([start_link/1,stop/1,lookup/3,begin_job/5,next/2,observe/4,finish/1,abort/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-define(M,ecai_merge_learning).
-define(MAX_BYTES,16777216).

start_link(File) when is_list(File),File=/=[] ->
    Path=filename:absname(File),
    gen_server:start_link({global,{?MODULE,node(),Path}},?MODULE,Path,[]);
start_link(_)->{error,invalid_file}.
stop(P)->gen_server:stop(P).
lookup(P,K,D)->gen_server:call(P,{lookup,K,D},infinity).
begin_job(P,K,D,Q,O)->gen_server:call(P,{open,K,D,Q,O},infinity).
next(P,Eligible)->gen_server:call(P,{choose,Eligible},infinity).
observe(P,Eligible,R,T)->gen_server:call(P,{observe,Eligible,R,T},infinity).
finish(P)->gen_server:call(P,finish,infinity).
abort(P)->gen_server:call(P,abort,infinity).

init(F)->
    try restore(F) of Entries->{ok,#{path=>F,entries=>Entries,active=>none}}
    catch _:_->{error,invalid_checkpoint} end.

handle_call({lookup,K,Deps},_,#{entries:=Db}=S)->
    try
        valid_key(K,Deps),
        Ans=case maps:find(K,Db) of
            {ok,#{deps:=Deps,seed:=Ts,learned:=L}}->{hit,Ts,length(L)};
            _->miss
        end,
        {reply,Ans,S}
    catch error:_->{reply,{error,invalid_key},S} end;
handle_call({open,K,D,Q,O},_,#{entries:=Db,active:=none}=S)->
    try
        valid_key(K,D),
        true=map_size(Db)<64 orelse is_map_key(K,Db),
        Job=prepare(K,D,Q,O,Db),
        {reply,{ok,maps:get(forecast,Job)},S#{active:=Job}}
    catch error:_->{reply,{error,invalid_session},S} end;
handle_call({open,_,_,_,_},_,S)->{reply,{error,busy},S};
handle_call(abort,_,S)->{reply,ok,S#{active:=none}};
handle_call(_,_,#{active:=none}=S)->{reply,{error,no_job},S};
handle_call(finish,_,#{active:=#{forecast:=null,bins:=Bins,request:=#{traces:=All},
                                entry:=#{key:=K,seed:=Ts}=E,model:=M},
                       entries:=Db,path:=F}=S)->
    Updated=Db#{K=>E#{model:=M,bins:=Bins,learned:=lists:nthtail(length(Ts),All)}},
    try save(F,Updated) of ok->{reply,ok,S#{entries:=Updated,active:=none}}
    catch _:_->{reply,{error,checkpoint_failed},S} end;
handle_call(finish,_,S)->{reply,{error,incomplete},S};
handle_call({choose,_},_,#{active:=#{forecast:=null}}=S)->{reply,done,S};
handle_call({choose,Eligible},_,#{active:=Job}=S)->
    try choose(Job,Eligible) of
        {Reply,N}->{reply,Reply,S#{active:=N}}
    catch error:_->{reply,{error,invalid_eligibility},S} end;
handle_call({observe,Eligible,R,T},_,#{active:=#{pending:={Sorted,#{receipt:=R}=Issued,Phases}}=Job}=S)->
    try
        true=length(Eligible)=:=length(Sorted),Sorted=lists:sort(Eligible),
        {N,Log}=accept(Job,Issued,T,Phases),
        {reply,{ok,Log},S#{active:=N#{entry=>maps:get(entry,Job)}}}
    catch
        throw:held_overlap->{reply,{error,held_overlap},S};
        error:_->{reply,{error,invalid_observation},S}
    end;
handle_call({observe,_,_,_},_,S)->{reply,{error,invalid_receipt},S};
handle_call(_,_,S)->{reply,{error,bad_request},S}.
handle_cast(_,S)->{noreply,S}.
handle_info(_,S)->{noreply,S}.

valid_key(K,D)->
    true=is_binary(K) andalso byte_size(K)>0 andalso byte_size(K)=<256,
    true=is_list(D) andalso length(D)>0 andalso length(D)=<256,
    Names=lists:map(fun([Name,H]) when is_binary(Name), byte_size(Name)>0,
                                     byte_size(Name)=<1024,is_binary(H),byte_size(H)=:=64 ->
                H=binary:encode_hex(binary:decode_hex(H),lowercase),Name
            end,D),
    Names=lists:usort(Names),ok.
validate_counts(Bs)->
    true=length(Bs)=<16,
    Bs=ecai_online_learning:update(Bs,-1,-1,0),ok.
entry(K,D,Seed,L,B0,Bins,Loss)->
    valid_key(K,D),
    true=is_integer(Loss) andalso Loss>=2 andalso Loss=<64,
    validate_counts(B0),validate_counts(Bins),
    true=length(Seed)+length(L)=<128,
    M=?M:new(Seed++L,[]),
    #{key=>K,deps=>D,seed=>Seed,learned=>L,prior=>B0,bins=>Bins,loss=>Loss,model=>M}.
row(#{key:=K,deps:=D,seed:=Ts,learned:=L,prior:=B,bins:=C,loss:=Loss})->[K,D,Ts,L,B,C,Loss].
save(File,Db)->
    Payload=iolist_to_binary(json:encode([row(V)||{_,V}<-lists:sort(maps:to_list(Db))])),
    true=byte_size(Payload)+36=< ?MAX_BYTES,
    Temp=File++"."++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12))),
    {ok,F}=file:open(Temp,[exclusive,write,binary,raw]),
    try
        try
            ok=file:change_mode(Temp,8#600),
            ok=file:write(F,[<<"EC34">>,crypto:hash(sha256,Payload),Payload]),ok=file:sync(F)
        after ok=file:close(F) end,
        ok=file:rename(Temp,File)
    after file:delete(Temp) end.
restore(File)->
    case file:open(File,[read,binary,raw]) of
        {error,enoent}->#{};
        {ok,F}->
            {ok,<<"EC34",H:32/binary,P/binary>>}=try file:read(F,?MAX_BYTES+1) after file:close(F) end,
            true=byte_size(P)+36=< ?MAX_BYTES,H=crypto:hash(sha256,P),
            Rows=json:decode(P),true=length(Rows)=<64,
            lists:foldl(fun([K,D,Seed,L,B0,Bins,Loss],Db)->
                false=is_map_key(K,Db),Db#{K=>entry(K,D,Seed,L,B0,Bins,Loss)}
            end,#{},Rows)
    end.

pin(X)->ecai_runtime_learning:hash(X).
ticket(null)->null;
ticket(#{ticket:=T})->T.
word(T)->lists:map(fun([I,_,_,_])->I end,T).
normalize(M,Keys) when map_size(M)=:=length(Keys)->
    case lists:all(fun(K)->maps:is_key(K,M) end,Keys) of
        true->M;
        false->maps:from_list([{K,maps:get(atom_to_binary(K),M)}||K<-Keys])
    end.
profile([I,P]) when is_binary(P),byte_size(P)>0,byte_size(P)=<256 -> I.
overlap(W,Xs)->lists:any(fun([_,_,Y])->lists:prefix(W,Y) end,Xs).

prepare(K,D,Request,Options,Db)->
    #{id:=Id,traces:=Seed,tests:=Xs}=Q=normalize(Request,[id,traces,tests]),
    #{bins:=Bs,loss:=Loss,mode:= <<"online">>,profiles:=Profiles}=normalize(Options,[bins,loss,mode,profiles]),
    true=is_binary(Id) andalso byte_size(Id)>0 andalso byte_size(Id)=<256,
    true=lists:all(fun(C)->C>=33 andalso C=<126 end,binary_to_list(Id)),
    true=length(Xs)>0 andalso length(Xs)=<128,
    Ps=lists:sort(Profiles),Prior=lists:sort(Bs),
    Ids=lists:map(fun profile/1,Ps),Ids=[I||[I,_,_]<-Xs],
    true=length(Xs)=:=length(lists:usort([P||[_,P]<-Ps])),
    true=length(Xs)=:=length(lists:usort([W||[_,_,W]<-Xs])),
    E=case maps:find(K,Db) of
        {ok,#{deps:=D}=Old}->
            #{seed:=Seed,prior:=Prior,loss:=Loss}=Old,Old;
        _->entry(K,D,Seed,[],Prior,Prior,Loss)
    end,
    #{model:=Machine,bins:=Current,learned:=Learned}=E,
    Ts=Seed++Learned,true=length(Ts)+length(Xs)=<128,
    false=lists:any(fun(T)->overlap(word(T),Xs) end,Ts),
    #{ties:=Ties}=?M:new([],Xs),
    M=Machine#{ties:=Ties,paths:=#{}},
    J=build(Q#{traces:=Ts},Ps,Current,Loss,<<"online">>,M,<<"reset">>),
    J#{entry=>E}.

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
