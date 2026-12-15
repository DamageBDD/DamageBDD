%% Lost-in-space reference verifier. Identical geometric tests for every index.
-module(ecai_stellar_solver).
-export([solve/4]).
-define(A, ecai_stellar_attitude).
solve(Cat,Index,Obs,O)->
    PairTol=maps:get(pair_tol,O)*?A:arcsec(), Tol=maps:get(fit_tol,O)*?A:arcsec(),
    Min=maps:get(min_matches,O), Cap=maps:get(max_hypotheses,O),
    Op=lists:reverse(ecai_stellar_index:pairs(Obs)),
    S0=#{hypotheses=>0,pair_comparisons=>0,bucket_lookups=>0,observation_pairs=>0,
         vector_checks=>0,solutions=>[],limit=>none},
    Ctx={Cat,Index,Obs,PairTol,Tol,Min,Cap,maps:get(noise,O)},
    S=case tuple_size(Obs)>=Min of true->search(Op,Ctx,S0);false->S0 end,
    finish(S,Tol,maps:get(noise,O),Min).
search([],_,S)->S;
search(_,_,#{limit:=Limit}=S) when Limit=/=none->S;
search([{A,I,J}|Rest],{_,Index,_,PairTol,_,_,_,_}=Ctx,S0)->
    {Ps,Checks,Bins}=ecai_stellar_index:candidates(Index,A,PairTol,none),
    S=inc(inc(inc(S0,pair_comparisons,Checks),bucket_lookups,Bins),observation_pairs,1),
    search(Rest,Ctx,try_pairs(Ps,I,J,Ctx,S)).
try_pairs([],_,_,_,S)->S;
try_pairs(_,_,_,_,#{limit:=Limit}=S) when Limit=/=none->S;
try_pairs([{_,C,D}|Rest],I,J,Ctx,S0)->
    S=try_one(C,D,I,J,Ctx,S0),
    try_pairs(Rest,I,J,Ctx,try_one(D,C,I,J,Ctx,S)).
try_one(_,_,_,_,_,#{limit:=Limit}=S) when Limit=/=none->S;
try_one(_,_,_,_,{_,_,_,_,_,_,Cap,_},#{hypotheses:=N}=S) when N>=Cap->S#{limit=>hypothesis_limit};
try_one(C,D,I,J,{Cat,_,Obs,_,Tol,Min,_,_},S0)->
    R=?A:triad(element(C,Cat),element(D,Cat),element(I,Obs),element(J,Obs)),
    Work=tuple_size(Cat)*tuple_size(Obs),
    S1=inc(inc(S0,hypotheses,1),vector_checks,Work),
    M=match(R,Cat,Obs,3*Tol),
    case length(M)>=Min of false->S1;true->
        R1=?A:refine(R,M,{Obs,Cat}), M1=match(R1,Cat,Obs,Tol), S2=inc(S1,vector_checks,Work),
        case length(M1)>=Min of false->S2;true->
            R2=?A:refine(R1,M1,{Obs,Cat}),M2=match(R2,Cat,Obs,Tol),S3=inc(S2,vector_checks,Work),
            case length(M2)>=Min of false->S3;true->add_solution({length(M2),rms(M2),R2,M2},Tol,S3) end
        end
    end.
inc(S,K,N)->maps:update_with(K,fun(V)->V+N end,S).
match(R,Cat,Obs,Tol)->
    Rt=?A:transpose(R), Gate=math:cos(Tol),
    All=lists:sort(lists:append([begin
        V=?A:mv(Rt,element(I,Obs)),
        [{?A:angle(V,element(J,Cat)),I,J}||J<-lists:seq(1,tuple_size(Cat)),?A:dot(V,element(J,Cat))>=Gate]
    end||I<-lists:seq(1,tuple_size(Obs))])),
    greedy(All,#{},#{},[]).
greedy([],_,_,Acc)->lists:reverse(Acc);
greedy([{_,I,J}=M|T],Os,Cs,Acc)->
    case maps:is_key(I,Os) orelse maps:is_key(J,Cs) of
        true->greedy(T,Os,Cs,Acc);
        false->greedy(T,Os#{I=>true},Cs#{J=>true},[M|Acc]) end.
rms(M)->math:sqrt(lists:sum([E*E||{E,_,_}<-M])/length(M)).
add_solution({_,_,R,_}=New,Tol,#{solutions:=Old}=S)->
    case lists:splitwith(fun({_,_,R0,_})->?A:rotation_error(R0,R)>=2*Tol end,Old) of
        {Before,[Hit|After]}->
            Best=case rank(New)<rank(Hit) of true->New;false->Hit end,
            S#{solutions=>Before++[Best|After]};
        {_,[]} when length(Old)>=64->S#{limit=>alternative_limit};
        {_,[]}->S#{solutions=>[New|Old]}
    end.
rank({N,E,R,M})->{-N,E,R,M}.
finish(#{solutions:=Solutions,limit:=Limit}=S,_Tol,Noise,Min)->
    Ordered=lists:sort(fun(A,B)->rank(A)<rank(B) end,Solutions),
    Base=#{<<"statistics">>=>stats(S),<<"min_matches">>=>Min,<<"alternatives">>=>length(Ordered),
           <<"limit">>=>atom_to_binary(Limit,utf8)},
    case Ordered of
        []->Base#{<<"status">>=>case Limit of none-><<"no_fix">>;_-><<"incomplete">> end,<<"candidate">>=>null};
        [{N,E,R,M}|Rest]->
            Amb=lists:any(fun({N0,E0,_,_})->N0=:=N andalso E0=<E+max(5,Noise)*?A:arcsec() end,Rest),
            Status=case {Limit,Amb} of {none,false}-><<"locked">>;{none,true}-><<"ambiguous">>;_-><<"incomplete">> end,
            Base#{<<"status">>=>Status,<<"candidate">>=>#{<<"matrix">>=>?A:json_matrix(R),
              <<"pose">>=>?A:pose(R),<<"rms_arcsec">>=>E/?A:arcsec(),
              <<"matches">>=>[#{<<"observation">>=>I,<<"star">>=>J,<<"residual_arcsec">>=>Err/?A:arcsec()}||{Err,I,J}<-M]}}
    end.
stats(S)->maps:from_list([{atom_to_binary(K,utf8),maps:get(K,S)}||K<-[hypotheses,pair_comparisons,bucket_lookups,observation_pairs,vector_checks]]).
