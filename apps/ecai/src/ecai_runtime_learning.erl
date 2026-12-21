%% ECAI positive evidence from an explicitly scoped prior execution.
%% The newest observation replaces the previous one, even on failure.
%% A missing, partial, stale or failed run never implies independence.
-module(ecai_runtime_learning).
-export([new/2, observe/4, learn/3, predict/4, predict_mfas/4, relations/1, root/1,
         save/2, load/2, hash/1, evidence/2]).

-define(FORMAT, <<"ecai.erm.execution/1">>).
-define(H(X), binary:encode_hex(crypto:hash(sha256,X),lowercase)).

%% Canonical wire data uses positional JSON arrays of UTF-8 strings,
%% integers and booleans. No atom creation, call arguments or return data.
hash(Value) -> ?H(json:encode(Value)).
new(Scope,Profile) ->
    true=name(Scope),true=digest(Profile),
    #{scope=>Scope,profile=>Profile,tip=>hash([?FORMAT,Scope,Profile]),seq=>0,history=>[],latest=>#{}}.
root(#{tip:=Tip})-> Tip.
name(X)->is_binary(X) andalso byte_size(X)>0 andalso byte_size(X)=<1024.
digest(X)->is_binary(X) andalso byte_size(X)=:=64 andalso
           re:run(X,<<"^[0-9a-f]{64}$">>,[{capture,none}])=:=match.

%% Run callback must return exactly 'pass' for use as training evidence.
%% An empty or failed capture invalidates any earlier matching suggestion.
observe(State,Context,Tasks,Options) when is_list(Tasks)->
    try
        _=check_run(State,Context),
        Names=[M||{M,H,Mods,Fun}<-Tasks,name(M),digest(H),is_list(Mods),
                    Mods=/=[],is_function(Fun,0)],
        true=length(lists:usort(Names))=:=length(Tasks),
        Rows=[begin
          {OK,T}=case ecai_runtime_trace:capture(Modules,Fun,Options) of
            {ok,Res,Trace}->{Res=:=pass,Trace};
            {error,_}->{false,#{complete=>false,events=>0,edges=>[]}}
          end,
          #{suite=>S,test_hash=>H,passed=>OK,trace=>T}
        end||{S,H,Modules,Fun}<-Tasks],
        true=length(Rows)=:=length(Tasks),
        learn(State,Context,Rows)
    catch error:_-> {error,bad_observation} end.

%% Scope, ordered revision, build profile, source and loaded-code digests
%% are caller-supplied pins. The host must establish their authenticity.
check_run(#{scope:=S,profile:=P,tip:=Prev,seq:=N},Context)->
    #{scope:=S,profile:=P,seq:=I,revision:=Rev,build:=Build}=Context,
    true=I=:=N+1,true=digest(Rev),true=digest(Build),
    {S,P,Prev,I,Rev,Build}.
learn(State,Context,Rows) ->
    try
        {S,P,Prev,I,Rev,Build}=check_run(State,Context),
        true=is_list(Rows) andalso Rows=/=[],
        Enc=lists:sort([encode_row(X)||X<-Rows]),
        true=length(Enc)=:=length(lists:usort([M||[M|_]<-Enc])),
        Ids=[[M,hash([?FORMAT,S,P,I,Rev,Build,R])]||[M|_]=R<-Enc],
        Tip=hash([?FORMAT,Prev,I,Rev,Build,Ids]),
        Latest=maps:from_list([{M,#{id=>H,root=>Tip,revision=>Rev,build=>Build,
              seq=>I,test_hash=>T,passed=>OK,complete=>Full,events=>K,edges=>Edges,
              targets=>lists:usort([D||[_,_,_,D,_,_,_,_]<-Edges])}}
            ||{[M,T,OK,Full,K,Edges],[M,H]}<-lists:zip(Enc,Ids)]),
        {ok,State#{latest:=Latest,seq:=I,tip:=Tip,
                   history:=[[I,Rev,Build,Enc]|maps:get(history,State)]}}
    catch error:_-> {error,bad_observation} end.

encode_row(#{suite:=M,test_hash:=T,passed:=OK,trace:=#{complete:=Full,events:=K,edges:=E}})->
    true=name(M),true=digest(T),true=is_boolean(OK),true=is_boolean(Full),
    true=is_integer(K) andalso K>=0,
    true=is_list(E),true=lists:all(fun valid/1,E),
    true=K=:=lists:sum([lists:last(X)||X<-E]),
    true=length(E)=:=length(lists:usort([lists:sublist(X,7)||X<-E])),
    [M,T,OK,Full,K,lists:sort(E)].
valid([C,F,A,M,G,B,O,K])->
    lists:all(fun name/1,[C,F,M,G]) andalso
    lists:all(fun(N)->is_integer(N) andalso N>=0 andalso N=<255 end,[A,B]) andalso
    (O=:= <<"root">> orelse O=:= <<"descendant">>) andalso is_integer(K) andalso K>0;
valid(_)->false.

evidence(#{latest:=Latest},Suite)->maps:find(Suite,Latest).

%% A suite exercised a module under a specific environment. This relation
%% is deliberately distinct from the static direct "calls" predicate.
relations(#{scope:=S,profile:=P,latest:=Latest})->
    [begin
        {ok,R}=ecai_relation:new({suite,S,P,M},exercised,D),
        ecai_relation:with_proof(R,maps:with([id,seq,revision,build,test_hash,root],Row))
     end||{M,#{passed:=true,complete:=true,targets:=Ds}=Row}<-lists:sort(maps:to_list(Latest)),D<-Ds].

%% A query must pin the previous revision, observation root, scope and
%% build profile. Changed is a list of production module binaries.
predict(State,Context,Tests,Changed)->
    predict_by(module,State,Context,Tests,Changed).

%% When a diff resolves to functions, require the entire target identity.
%% Entries are [ModuleBinary, FunctionBinary, Arity] with no atom creation.
predict_mfas(State,Context,Tests,Changed)->
    predict_by(mfa,State,Context,Tests,Changed).
valid_target(module,M)->name(M);
valid_target(mfa,[M,F,A])->name(M) andalso name(F) andalso is_integer(A) andalso A>=0 andalso A=<255;
valid_target(_,_)->false.
lookup(module,S,M)->evidence(S,M);
lookup(mfa,S,M)->
    case evidence(S,M) of
        {ok,#{edges:=E}=Row}->
            Keys=lists:usort([[D,G,A]||[_,_,_,D,G,A,_,_]<-E]),
            {ok,Row#{targets:=Keys}};
        error->error
    end.
predict_by(Mode,State,Context,Tests,Changed)->
    try
        #{scope:=S,profile:=P,tip:=Tip,seq:=Seq,history:=[[Seq,Rev,_,_]|_]}=State,
        #{scope:=S,profile:=P,parent:=Tip,base:=Rev,seq:=Next}=Context,
        true=Next=:=Seq+1,true=lists:all(fun(D)->valid_target(Mode,D) end,Changed),
        true=lists:all(fun({M,H})->name(M) andalso digest(H) end,maps:to_list(Tests)),
        Delta=maps:from_keys(Changed,true),
        Rows=[recommend(M,H,lookup(Mode,State,M),Delta)||{M,H}<-lists:sort(maps:to_list(Tests))],
        Order=[M||{_,M}<-lists:sort([{-length(D),M}||#{suite:=M,matched:=D}<-Rows,D=/=[]])],
        {ok,#{authority=>advisory,root=>Tip,ranking=>Order,observations=>Rows}}
    catch error:_-> {error,stale_or_invalid_context} end.

recommend(M,_,error,_) -> #{suite=>M,status=>no_history,matched=>[]};
recommend(M,H,{ok,#{test_hash:=T,complete:=C,passed:=OK,targets:=Ds,id:=Id}},Delta)->
    {Status,Hits}=if H=/=T->{stale_test,[]};
                     not C->{incomplete,[]};
                     not OK->{failed_run,[]};
                     true->case [D||D<-Ds,maps:is_key(D,Delta)] of
                        []->{no_observed_match,[]}; L->{observed,L} end
                  end,
    #{suite=>M,status=>Status,matched=>Hits,witness=>Id}.

%% Immutable snapshot. Caller retains the root separately. Use a new path
%% for each run. Recovery validates every row against the pinned digest.
save(Path,#{scope:=S,profile:=P,history:=H,tip:=Tip})->
    case file:open(Path,[exclusive,write,raw,binary]) of
        {ok,F}->
            Result=try
                case file:write(F,json:encode([?FORMAT,S,P,lists:reverse(H),Tip])) of
                    ok->file:sync(F);
                    Err->Err
                end
            after ok=file:close(F) end,
            case Result of ok->{ok,Tip}; Error->Error end;
        Error->Error
    end.

load(Path,Expected)->
    case file:read_file(Path) of
        {ok,Bin}->
            try
                [?FORMAT,S,P,H,Expected]=json:decode(Bin),
                State=lists:foldl(fun([I,R,B,Rows],Acc)->
                    Data=[#{suite=>M,test_hash=>T,passed=>OK,
                         trace=>#{complete=>Full,events=>K,edges=>E}}||[M,T,OK,Full,K,E]<-Rows],
                    true=length(Rows)=:=length(Data),
                    {ok,A}=learn(Acc,#{scope=>S,profile=>P,seq=>I,revision=>R,build=>B},Data),A
                end,new(S,P),H),
                Expected=root(State),H=lists:reverse(maps:get(history,State)),{ok,State}
            catch _:_->{error,invalid_history} end;
        Error->Error
    end.
