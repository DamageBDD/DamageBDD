%% Seeded, synthetic observations. Truth is passed only to the experiment evaluator.
-module(ecai_stellar_sim).
-export([simulate/3, observations/1]).
-define(A,ecai_stellar_attitude).
simulate(Cat,V,O)->
    Seed=maps:get(seed,O), Rand=rand:seed_s(exsplus,{Seed,Seed+17,Seed+101}),
    R=?A:camera(maps:get(ra,O),maps:get(dec,O),maps:get(roll,O)),
    Limit=math:cos(maps:get(fov,O)*?A:degrees()/2), Sigma=maps:get(noise,O)*?A:arcsec(),
    Ranked=lists:sort([{maps:get(<<"mag">>,Star),I,B}||{I,Star}<-lists:zip(lists:seq(1,length(Cat)),Cat),
        B<-[?A:mv(R,element(I,V))],element(3,B)>=Limit]),
    Selected=lists:sublist(Ranked,maps:get(max_stars,O)),
    {True,S1}=lists:mapfoldl(fun({_,I,B},S)->
        {G1,T1}=gauss(S),{G2,T2}=gauss(T1),
        Axis=case abs(element(3,B))<0.9 of true->{0.0,0.0,1.0};false->{0.0,1.0,0.0} end,
        T=?A:unit(?A:cross(B,Axis)),U=?A:cross(B,T),
        {{I,?A:unit(?A:add(B,?A:add(?A:scale(T,G1*Sigma),?A:scale(U,G2*Sigma))))},T2}
    end,Rand,Selected),
    {False,S2}=lists:mapfoldl(fun(_,S)->
        {P,T1}=rand:uniform_s(S),{Q,T2}=rand:uniform_s(T1),Z=Limit+(1-Limit)*P,
        A=2*math:pi()*Q,H=math:sqrt(max(0,1-Z*Z)),{{0,{H*math:cos(A),H*math:sin(A),Z}},T2}
    end,S1,lists:seq(1,maps:get(outliers,O))),
    {Shuffle,_}=lists:mapfoldl(fun(P,S)->{K,T}=rand:uniform_s(S),{{K,P},T} end,S2,True++False),
    Rows=[P||{_,P}<-lists:sort(Shuffle)],
    {list_to_tuple([B||{_,B}<-Rows]),[I||{I,_}<-Rows],R}.
gauss(S)->{U,T1}=rand:uniform_s(S),{V,T2}=rand:uniform_s(T1),
    {math:sqrt(-2*math:log(max(U,1.0e-15)))*math:cos(2*math:pi()*V),T2}.
observations(L)->list_to_tuple([?A:unit(list_to_tuple(V))||V<-L]).
