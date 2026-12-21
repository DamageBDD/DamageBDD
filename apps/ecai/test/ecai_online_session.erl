%% One execution ticket at a time. Only fresh, completed observations can
%% teach a later forecast. The profile table never enters the forecast model.
-module(ecai_online_session).
-export([start/2, next/2, observe/4, status/1]).
-define(M,ecai_online_learning).

pin(X) -> ecai_runtime_learning:hash(X).

normalize(M,Keys) when map_size(M)=:=length(Keys) ->
    case lists:all(fun(K)->maps:is_key(K,M) end,Keys) of
        true -> M;
        false -> maps:from_list([{K,maps:get(atom_to_binary(K),M)} || K<-Keys])
    end.

%% The externally replayable digest commits to the model ticket. A local
%% seal additionally checks cached data before reuse, without another fit.
cache(State) -> crypto:hash(sha256,term_to_binary(State,[deterministic])).
ticket(null) -> null;
ticket(#{ticket:=T}) -> T.

digest(#{request:=#{id:=I,traces:=Ts,tests:=Xs}=Q,profiles:=Ps,bins:=Bins,
         loss:=L,mode:=M,forecast:=F,chain:=H}) when map_size(Q)=:=3 ->
    pin([<<"ecai.online.session/31">>,I,Ts,Xs,Ps,Bins,L,M,ticket(F),H]).

seal(Q,Ps,Bins,L,M,F,H) ->
    S=#{request=>Q,profiles=>Ps,bins=>Bins,loss=>L,mode=>M,forecast=>F,chain=>H},
    S#{digest=>digest(S),seal=>cache(S)}.

-spec status(term()) -> {ok,binary(),binary() | null} | {error,invalid_session}.
status(#{digest:=D,seal:=Seal,forecast:=F}=S) when map_size(S)=:=9 ->
    try
        D=digest(S),Seal=cache(maps:without([seal,digest],S)),
        {ok,D,ticket(F)}
    catch error:_ -> {error,invalid_session}
    end;
status(_) -> {error,invalid_session}.

word(T) -> lists:map(fun([I,_,_,_])->I end,T).
overlaps(Inputs,Xs) -> lists:any(fun([_,_,W])->lists:prefix(Inputs,W) end,Xs).
profile([I,P]) when is_binary(P),byte_size(P)>0,byte_size(P)=<256 -> I.

-spec start(term(),term()) -> {ok,map()} | {error,invalid_session}.
start(Request,Options) ->
    try
        #{traces:=Ts,tests:=Xs}=Q=normalize(Request,[id,traces,tests]),
        #{bins:=Bs,loss:=L,mode:=M,profiles:=Profiles}=
            normalize(Options,[bins,loss,mode,profiles]),
        true=length(Xs)>0 andalso length(Xs)=<128 andalso length(Ts)=<128,
        true=length(Bs)=<16 andalso length(Profiles)=:=length(Xs),
        true=is_integer(L) andalso L>=2 andalso L=<64,
        true=M=:= <<"raw">> orelse M=:= <<"online">>,
        Ps=lists:sort(Profiles),Bins=lists:sort(Bs),
        true=lists:all(fun([_,_,N])->is_integer(N) andalso N=<1000000 end,Bins),
        true=length(Ts)+length(lists:usort([P||[_,P]<-Ps]))=<128,
        Ids=lists:map(fun profile/1,Ps),
        Ids=[I||[I,_,_]<-Xs], Ids=lists:usort(Ids),
        true=length(Xs)=:=length(lists:usort([W||[_,_,W]<-Xs])),
        false=lists:any(fun(T)->overlaps(word(T),Xs) end,Ts),
        {ok,F}=?M:forecast(Q,Bins,L,M),
        {ok,seal(Q,Ps,Bins,L,M,F,<<"reset">>)}
    catch error:_ -> {error,invalid_session}
    end.

%% A receipt binds the full pending inventory, caller's eligibility set,
%% forecast BEFORE the call, earlier observations and the chosen test.
next(State,Eligible) ->
    case status(State) of
        {ok,_,null} -> done;
        {ok,D,_} -> choose(State,D,Eligible);
        Error -> Error
    end.

choose(_,_,[]) -> {error,no_eligible};
choose(#{forecast:=#{ranking:=Order}=F},D,Eligible) ->
    try
        true=length(Eligible)=<length(Order),
        Sorted=lists:usort(Eligible),
        true=length(Sorted)=:=length(Eligible),
        []=Sorted--Order,
        Allowed=maps:from_keys(Sorted,true),
        [Id|_]=[I||I<-Order,maps:is_key(I,Allowed)],
        R=pin([<<"ecai.online.execute/31">>,D,Sorted,Id]),
        {execute,Id,R,F}
    catch error:_ -> {error,invalid_eligibility}
    end.

observe(State,Eligible,Receipt,T) ->
    case next(State,Eligible) of
        {execute,Id,Receipt,F} -> accept(State,Id,Receipt,T,F);
        {execute,_,_,_} -> {error,invalid_receipt};
        done -> {error,closed};
        Error -> Error
    end.

accept(#{request:=#{tests:=Xs,traces:=Ts}=Q,profiles:=Ps,bins:=Bins,
         loss:=L,mode:=M},Id,R,T,#{raw:=Raw,keys:=Keys}) ->
    try
        [[_,_,W]]=[X||[I,_,_]=X<-Xs,I=:=Id],
        true=length(T)>0 andalso length(T)=<length(W),
        Inputs=word(T),
        true=lists:prefix(Inputs,W),
        Others=[X||[I,_,_]=X<-Xs,I=/=Id],
        case overlaps(Inputs,Others) of
            true -> {error,held_overlap};
            false ->
                [[_,Profile]]=[P||[I,_]=P<-Ps,I=:=Id],
                %% Siblings leave the comparison together. Their expected
                %% codes and outcomes contribute no new training record.
                Ps1=[P||[_,K]=P<-Ps,K=/=Profile],
                Pending=maps:from_keys([I||[I,_]<-Ps1],true),
                Xs1=[X||[I,_,_]=X<-Others,maps:is_key(I,Pending)],
                Q1=Q#{tests=>Xs1,traces=>Ts++[T]},
                [{Key,Pred}]=[{K,Y}||{#{test:=I,result:=Y},K}<-lists:zip(Raw,Keys),I=:=Id],
                [_,_,_,Actual]=lists:last(T),
                true=is_integer(Actual) andalso Actual>=0,
                Bins1=?M:update(Bins,Key,Pred,Actual),
                F1=refresh(Q1,Bins1,L,M),
                H=pin([<<"ecai.online.observed/31">>,R,T]),
                {ok,seal(Q1,Ps1,Bins1,L,M,F1,H)}
        end
    catch error:_ -> {error,invalid_observation}
    end.

refresh(#{tests:=[]}=Q,_,_,_) ->
    %% Validate the final trace and all shared prefixes without forecasting
    %% any retired test. The ordinary inference API requires a nonempty pool.
    {ok,_}=ecai_trace_inference:predict(Q#{tests=>[[<<"validation">>,0,[0]]]}),
    null;
refresh(Q,Bins,L,M) ->
    {ok,F}=?M:forecast(Q,Bins,L,M),
    F.
