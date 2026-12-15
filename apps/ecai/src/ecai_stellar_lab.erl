%% Bounded reproducible research experiment; no node state, network or external writes.
-module(ecai_stellar_lab).
-export([info/0, normalize/1, run/1, verify/1, digest/1]).
-define(A,ecai_stellar_attitude).
-define(VERSION,<<"stellar-erlang-v1">>).
info()->#{<<"version">>=>?VERSION,<<"native_available">>=>ecai_stellar_index:native_available(),
          <<"max_catalogue">>=>512,<<"max_observations">>=>14,<<"max_trials">>=>8,
          <<"max_hypotheses">>=>20000,<<"max_vector_work">>=>80000000,
          <<"bin_width_deg">>=>0.25,<<"bright_catalogue">>=>ecai_stellar_catalog:bright(),
          <<"bright_source">>=><<"Prior Stellar v1 fixture; approximate 2026-12-10 mean-of-date navigation directions, https://navmuseum.com/navigational-stars/">>,
          <<"defaults">>=>defaults()}.
defaults()->#{<<"catalogue">>=><<"bright">>,<<"synthetic_count">>=>128,
    <<"frame">>=><<"">>,<<"source">>=><<"">>,<<"stars">>=>[],<<"observations">>=>[],
    <<"ra_deg">>=>85.0,<<"dec_deg">>=>-5.0,<<"roll_deg">>=>25.0,
    <<"fov_deg">>=>100.0,<<"noise_arcsec">>=>30.0,<<"noise_step_arcsec">>=>0.0,
    <<"outliers">>=>1,<<"max_stars">>=>10,<<"seed">>=>1,<<"trials">>=>1,
    <<"pair_tolerance_arcsec">>=>0.0,<<"fit_tolerance_arcsec">>=>0.0,
    <<"min_matches">>=>0,<<"max_hypotheses">>=>1500,<<"success_arcsec">>=>100.0,
    <<"modes">>=>[<<"sorted">>,<<"scan">>,<<"native">>]}.
normalize(Input) when is_map(Input)->
    try
        Defaults=defaults(),
        ensure(lists:all(fun(K)->maps:is_key(K,Defaults) end,maps:keys(Input)),unknown_option),
        M=maps:merge(Defaults,Input),
        Catalogue=choice(M,<<"catalogue">>,[<<"bright">>,<<"synthetic">>,<<"custom">>]),
        Count=int(M,<<"synthetic_count">>,4,512),
        Frame=text(M,<<"frame">>,160), Source=text(M,<<"source">>,240),
        Stars=case Catalogue of <<"custom">>->
            ensure(byte_size(Frame)>0 andalso byte_size(Source)>0,custom_frame_and_source_required),
            ecai_stellar_catalog:validate(maps:get(<<"stars">>,M));_->[] end,
        Obs=obs(maps:get(<<"observations">>,M)),
        Trials=int(M,<<"trials">>,1,8), Seed=int(M,<<"seed">>,1,2147483630),
        ensure(Obs=:=[] orelse Trials=:=1,imported_observations_require_one_trial),
        N=num(M,<<"noise_arcsec">>,0,1200), Step=num(M,<<"noise_step_arcsec">>,0,1200),
        ensure(N+(Trials-1)*Step=<1200,noise_sweep_limit),
        MaxStars=int(M,<<"max_stars">>,4,14), Out=int(M,<<"outliers">>,0,6),
        ensure(MaxStars+Out=<14,observation_count_limit),
        Modes=maps:get(<<"modes">>,M),
        ensure(is_list(Modes) andalso Modes=/=[] andalso length(Modes)=<3 andalso
            length(lists:usort(Modes))=:=length(Modes) andalso lists:all(fun(V)->lists:member(V,[<<"scan">>,<<"sorted">>,<<"native">>]) end,Modes),invalid_modes),
        Min=int(M,<<"min_matches">>,0,14), ensure(Min=:=0 orelse Min>=4,invalid_min_matches),
        {ok,M#{<<"catalogue">>=>Catalogue,<<"synthetic_count">>=>Count,
          <<"frame">>=>Frame,<<"source">>=>Source,<<"stars">>=>Stars,<<"observations">>=>Obs,
          <<"ra_deg">>=>num(M,<<"ra_deg">>,0,359.999999999999),
          <<"dec_deg">>=>num(M,<<"dec_deg">>,-90,90),<<"roll_deg">>=>num(M,<<"roll_deg">>,-180,180),
          <<"fov_deg">>=>num(M,<<"fov_deg">>,5,170),<<"noise_arcsec">>=>N,<<"noise_step_arcsec">>=>Step,
          <<"outliers">>=>Out,<<"max_stars">>=>MaxStars,<<"seed">>=>Seed,<<"trials">>=>Trials,
          <<"pair_tolerance_arcsec">>=>num(M,<<"pair_tolerance_arcsec">>,0,6000),
          <<"fit_tolerance_arcsec">>=>num(M,<<"fit_tolerance_arcsec">>,0,6000),
          <<"min_matches">>=>Min,<<"max_hypotheses">>=>int(M,<<"max_hypotheses">>,1,20000),
          <<"success_arcsec">>=>num(M,<<"success_arcsec">>,0.001,7200),<<"modes">>=>Modes}}
    catch error:Why when is_atom(Why)->{error,Why};error:_-> {error,invalid_options} end;
normalize(_)->{error,invalid_options}.
ensure(true,_)->ok;
ensure(false,Why)->error(Why).
choice(M,K,L)->V=maps:get(K,M),case lists:member(V,L) of true->V;false->error(invalid_catalogue) end.
int(M,K,L,H)->V=maps:get(K,M),case is_integer(V) andalso V>=L andalso V=<H of true->V;false->error(invalid_integer_option) end.
num(M,K,L,H)->V=maps:get(K,M),case is_number(V) andalso V>=L andalso V=<H of true->float(V);false->error(invalid_numeric_option) end.
text(M,K,Max)->V=maps:get(K,M),case is_binary(V) andalso byte_size(V)=<Max of true->V;false->error(invalid_text_option) end.
obs(L) when is_list(L),length(L)=<14 -> [obs_vector(V)||V<-L];
obs(_)->error(invalid_observations).
obs_vector([X,Y,Z]) when is_number(X),is_number(Y),is_number(Z),abs(X)=<1.01,abs(Y)=<1.01,abs(Z)=<1.01 ->
    Norm=?A:norm({X,Y,Z}),case Norm>=0.99 andalso Norm=<1.01 of true->[float(X),float(Y),float(Z)];false->error(non_unit_observation) end;
obs_vector(_)->error(invalid_observation_vector).
run(Input)->case normalize(Input) of {ok,M}->execute(M);Error->Error end.
execute(M)->
    Cat=case maps:get(<<"catalogue">>,M) of
        <<"bright">>->ecai_stellar_catalog:bright();
        <<"synthetic">>->ecai_stellar_catalog:synthetic(maps:get(<<"synthetic_count">>,M));
        <<"custom">>->maps:get(<<"stars">>,M) end,
    Modes=maps:get(<<"modes">>,M), Trials=maps:get(<<"trials">>,M),
    Native=lists:member(<<"native">>,Modes) andalso ecai_stellar_index:native_available(),
    Enabled=[Mode||Mode<-Modes,Mode=/=<<"native">> orelse Native],
    %% Preflight upper bound on vector comparisons (three matching passes per hypothesis).
    ObsMax=case maps:get(<<"observations">>,M) of []->maps:get(<<"max_stars">>,M)+maps:get(<<"outliers">>,M);O->length(O) end,
    Work=length(Cat)*ObsMax*maps:get(<<"max_hypotheses">>,M)*Trials*length(Enabled)*3,
    ScanWork=case lists:member(<<"scan">>,Enabled) of
        true->length(Cat)*(length(Cat)-1) div 2 * (ObsMax*(ObsMax-1) div 2) * Trials;
        false->0 end,
    case Work>80000000 orelse ScanWork>50000000 of true->{error,experiment_work_limit};false->
        Start=erlang:monotonic_time(microsecond),V=ecai_stellar_catalog:vectors(Cat),Pairs=ecai_stellar_index:pairs(V),
        PairUs=elapsed(Start),
        Built=[begin {Us,I}=timer:tc(ecai_stellar_index,build,[Pairs,mode_atom(Mode)]), {Mode,I,Us} end||Mode<-Enabled],
        Runs=[trial(M,Cat,V,Built,I)||I<-lists:seq(0,Trials-1)],
        Evidence=#{<<"version">>=>?VERSION,<<"otp_release">>=>list_to_binary(erlang:system_info(otp_release)),
            <<"request">>=>M,<<"catalogue">>=>Cat,<<"catalogue_sha256">>=>digest(Cat),
            <<"native_used">>=>Native,<<"pair_count">>=>length(Pairs),
            <<"catalogue_frame">>=>catalogue_frame(M),<<"catalogue_source">>=>catalogue_source(M),
            <<"agreement">>=>agreement(Runs),<<"trials">>=>[R||{R,_}<-Runs],
            <<"skipped_modes">>=>Modes--Enabled},
        Timings=#{<<"pair_build_us">>=>PairUs,<<"index_build_us">>=>maps:from_list([{Mode,Us}||{Mode,_,Us}<-Built]),
            <<"trials">>=>[T||{_,T}<-Runs],<<"total_us">>=>elapsed(Start)},
        {ok,#{<<"evidence">>=>Evidence,<<"sha256">>=>digest(Evidence),<<"timings">>=>Timings,
              <<"summary">>=>summary(Enabled,Runs)}}
    end.
catalogue_frame(#{<<"catalogue">>:=<<"bright">>})-><<"Approximate mean-of-date, 2026-12-10">>;
catalogue_frame(#{<<"catalogue">>:=<<"synthetic">>})-><<"Synthetic unit sphere">>;
catalogue_frame(M)->maps:get(<<"frame">>,M).
catalogue_source(#{<<"catalogue">>:=<<"bright">>})-><<"Stellar v1 fixture; https://navmuseum.com/navigational-stars/">>;
catalogue_source(#{<<"catalogue">>:=<<"synthetic">>})-><<"Fixed Fibonacci sphere; artificial directions">>;
catalogue_source(M)->maps:get(<<"source">>,M).
agreement(Runs)->[begin
    R=maps:get(<<"results">>,Trial), Values=maps:values(R),
    case Values of []->null;[_]->null;[First|Rest]->
        lists:all(fun(V)->maps:without([<<"statistics">>],V)=:=maps:without([<<"statistics">>],First) end,Rest)
    end end||{Trial,_}<-Runs].
mode_atom(<<"scan">>)->scan;mode_atom(<<"sorted">>)->sorted;mode_atom(<<"native">>)->native.
elapsed(Start)->erlang:monotonic_time(microsecond)-Start.
trial(M,Cat,V,Built,I)->
    N=maps:get(<<"noise_arcsec">>,M)+I*maps:get(<<"noise_step_arcsec">>,M),Seed=maps:get(<<"seed">>,M)+I,
    {Obs,IDs,Truth}=case maps:get(<<"observations">>,M) of
        []->ecai_stellar_sim:simulate(Cat,V,#{seed=>Seed,noise=>N,ra=>maps:get(<<"ra_deg">>,M),dec=>maps:get(<<"dec_deg">>,M),
            roll=>maps:get(<<"roll_deg">>,M),fov=>maps:get(<<"fov_deg">>,M),max_stars=>maps:get(<<"max_stars">>,M),outliers=>maps:get(<<"outliers">>,M)});
        O->{ecai_stellar_sim:observations(O),null,null} end,
    Min=case maps:get(<<"min_matches">>,M) of 0->max(4,ceil(tuple_size(Obs)*0.65));K->K end,
    PairTol=auto(maps:get(<<"pair_tolerance_arcsec">>,M),max(12.0,5*N)),
    FitTol=auto(maps:get(<<"fit_tolerance_arcsec">>,M),max(15.0,5*N)),
    Options=#{noise=>N,pair_tol=>PairTol,fit_tol=>FitTol,min_matches=>Min,max_hypotheses=>maps:get(<<"max_hypotheses">>,M)},
    Results=[begin {Us,Result}=timer:tc(ecai_stellar_solver,solve,[V,Idx,Obs,Options]),
        {Mode,Result#{<<"truth_metrics">>=>metrics(Result,IDs,Truth,maps:get(<<"success_arcsec">>,M))},Us} end||{Mode,Idx,_}<-Built],
    {#{<<"seed">>=>Seed,<<"noise_arcsec">>=>N,<<"pair_tolerance_arcsec">>=>PairTol,<<"fit_tolerance_arcsec">>=>FitTol,
        <<"observations">>=>[tuple_to_list(B)||B<-tuple_to_list(Obs)],<<"truth_ids">>=>IDs,
        <<"truth_matrix">>=>case Truth of null->null;_->?A:json_matrix(Truth) end,
        <<"results">>=>maps:from_list([{Mode,R}||{Mode,R,_}<-Results])},
      maps:from_list([{Mode,Us}||{Mode,_,Us}<-Results])}.
auto(Value, Default) when is_float(Value), Value == 0.0 -> Default;
auto(Value, _) -> Value.
metrics(_,null,null,_)->null;
metrics(#{<<"candidate">>:=null},IDs,_,_)->
    #{<<"correct_matches">>=>0,<<"false_matches">>=>0,<<"missed_true">>=>length([I||I<-IDs,I>0]),
      <<"false_detections_rejected">>=>length([I||I<-IDs,I=:=0]),<<"attitude_error_arcsec">>=>null,<<"false_lock">>=>false};
metrics(#{<<"candidate">>:=C,<<"status">>:=Status},IDs,Truth,Threshold)->
    Matches=maps:get(<<"matches">>,C), Correct=length([ok||#{<<"observation">>:=I,<<"star">>:=J}<-Matches,lists:nth(I,IDs)=:=J]),
    False=length(Matches)-Correct, Out=length([I||I<-IDs,I=:=0]),
    UsedOut=length([ok||#{<<"observation">>:=I}<-Matches,lists:nth(I,IDs)=:=0]),
    R=list_to_tuple([list_to_tuple(Row)||Row<-maps:get(<<"matrix">>,C)]),Error=?A:rotation_error(R,Truth)/?A:arcsec(),
    #{<<"correct_matches">>=>Correct,<<"false_matches">>=>False,<<"missed_true">>=>length(IDs)-Out-Correct,
      <<"false_detections_rejected">>=>Out-UsedOut,<<"attitude_error_arcsec">>=>Error,
      <<"false_lock">>=>Status=:=<<"locked">> andalso (False>0 orelse Error>Threshold)}.
summary(Modes,Runs)->maps:from_list([{Mode,mode_summary(Mode,Runs)}||Mode<-Modes]).
mode_summary(Mode,Runs)->
    Rs=[maps:get(Mode,maps:get(<<"results">>,R))||{R,_}<-Runs],
    Ts=lists:sort([maps:get(Mode,T)||{_,T}<-Runs]),
    Statuses=[maps:get(<<"status">>,R)||R<-Rs],
    Truth=[T||R<-Rs,T<-[maps:get(<<"truth_metrics">>,R)],T=/=null],
    Errors=lists:sort([E||R<-Rs,maps:get(<<"status">>,R)=:=<<"locked">>,
        T<-[maps:get(<<"truth_metrics">>,R)],T=/=null,E<-[maps:get(<<"attitude_error_arcsec">>,T)],E=/=null]),
    #{<<"trials">>=>length(Rs),<<"locked">>=>length([S||S<-Statuses,S=:=<<"locked">>]),
      <<"no_fix">>=>length([S||S<-Statuses,S=:=<<"no_fix">>]),<<"ambiguous">>=>length([S||S<-Statuses,S=:=<<"ambiguous">>]),
      <<"incomplete">>=>length([S||S<-Statuses,S=:=<<"incomplete">>]),
      <<"false_locks">>=>case Truth of []->null;_->length([T||T<-Truth,maps:get(<<"false_lock">>,T)]) end,
      <<"median_us">>=>percentile(Ts,0.5),<<"p95_us">>=>percentile(Ts,0.95),
      <<"p95_locked_error_arcsec">>=>percentile(Errors,0.95)}.
percentile([],_) -> null;
percentile(L,P)->lists:nth(max(1,ceil(length(L)*P)),L).
%% Canonical binary JSON subset: sorted keys, length-prefixed UTF-8, binary64
%% numbers. 1 and 1.0 (and signed zero) are identical after a browser roundtrip.
%% All generated integers are within the exact binary64 integer range.
%% Timings/summary are outside the evidence. This is NOT a signature.
digest(T)->binary:encode_hex(crypto:hash(sha256,[<<"ECAI-STELLAR-EVIDENCE-V1",0>>,canonical(T)])).
canonical(null)-><<"n">>;
canonical(true)-><<"t">>;
canonical(false)-><<"f">>;
canonical(N) when is_number(N),abs(N)=<9007199254740991 ->
    F=case N==0 of true->0.0;false->float(N) end, <<"d",F:64/float-big>>;
canonical(B) when is_binary(B)->[<<"s",(byte_size(B)):32>>,B];
canonical(L) when is_list(L)->[<<"[",(length(L)):32>>,[canonical(V)||V<-L]];
canonical(M) when is_map(M)->
    Ks=lists:sort(maps:keys(M)),[<<"{",(length(Ks)):32>>,[[canonical(K),canonical(maps:get(K,M))]||K<-Ks]].
verify(#{<<"evidence">>:=E,<<"sha256">>:=Hash}) when is_map(E),is_binary(Hash),byte_size(Hash)=:=64 ->
    case (try digest(E)=:=Hash catch _:_ -> false end) of false->{error,evidence_checksum_mismatch};true->
        case run(maps:get(<<"request">>,E,undefined)) of
            {ok,#{<<"sha256">>:=Actual}}->{ok,#{<<"verified">>=>Actual=:=Hash,<<"expected_sha256">>=>Hash,<<"replayed_sha256">>=>Actual}};
            Error->Error end end;
verify(_)->{error,invalid_receipt}.
