%% Deterministic inertial-to-body attitude geometry. No catalogue or truth in refinement.
-module(ecai_stellar_attitude).
-export([vector/2, angle/2, dot/2, cross/2, unit/1, add/2, scale/2,
         norm/1, mv/2, transpose/1, mm/2, camera/3, pose/1,
         triad/4, rotation_error/2, refine/3, arcsec/0, degrees/0, json_matrix/1]).
degrees()->math:pi()/180.
arcsec()->degrees()/3600.
vector(RA,Dec)->A=RA*degrees(), D=Dec*degrees(), {math:cos(D)*math:cos(A),math:cos(D)*math:sin(A),math:sin(D)}.
dot({A,B,C},{X,Y,Z})->A*X+B*Y+C*Z.
cross({A,B,C},{X,Y,Z})->{B*Z-C*Y,C*X-A*Z,A*Y-B*X}.
add({A,B,C},{X,Y,Z})->{A+X,B+Y,C+Z}.
scale({A,B,C},S)->{A*S,B*S,C*S}.
norm(V)->math:sqrt(dot(V,V)).
unit(V)->scale(V,1/norm(V)).
angle(A,B)->math:atan2(norm(cross(A,B)),dot(A,B)).
mv({A,B,C},V)->{dot(A,V),dot(B,V),dot(C,V)}.
transpose({{A,B,C},{D,E,F},{G,H,I}})->{{A,D,G},{B,E,H},{C,F,I}}.
mm({A,B,C},M)->T=transpose(M), {mv(T,A),mv(T,B),mv(T,C)}.
identity()->{{1.0,0.0,0.0},{0.0,1.0,0.0},{0.0,0.0,1.0}}.
camera(RA,Dec,Roll)->
    A=RA*degrees(), D=Dec*degrees(), R=Roll*degrees(),
    E={-math:sin(A),math:cos(A),0.0}, N={-math:sin(D)*math:cos(A),-math:sin(D)*math:sin(A),math:cos(D)},
    {add(scale(E,math:cos(R)),scale(N,math:sin(R))),add(scale(E,-math:sin(R)),scale(N,math:cos(R))),vector(RA,Dec)}.
pose({X,_,{A,B,C}})->
    RA0=math:atan2(B,A)/degrees(), RA=case RA0<0 of true->RA0+360;false->RA0 end,
    Dec=math:atan2(C,math:sqrt(A*A+B*B))/degrees(),
    {E,N,_}=camera(RA,Dec,0),
    #{<<"ra_deg">>=>RA,<<"dec_deg">>=>Dec,<<"roll_deg">>=>math:atan2(dot(X,N),dot(X,E))/degrees()}.
frame(A,B)->Z=unit(cross(A,B)),transpose({A,cross(Z,A),Z}).
triad(A,B,C,D)->mm(frame(C,D),transpose(frame(A,B))).
rotation_error(A,B)->
    {{R11,R12,R13},{R21,R22,R23},{R31,R32,R33}}=mm(A,transpose(B)),
    math:atan2(norm({R32-R23,R13-R31,R21-R12}),R11+R22+R33-1).
rod(W)->
    T=norm(W), case T<1.0e-15 of true->identity();false->
        {X,Y,Z}=scale(W,1/T), C=math:cos(T), S=math:sin(T), K=1-C,
        {{C+X*X*K,X*Y*K-Z*S,X*Z*K+Y*S},
         {Y*X*K+Z*S,C+Y*Y*K,Y*Z*K-X*S},
         {Z*X*K-Y*S,Z*Y*K+X*S,C+Z*Z*K}}
    end.
refine(R,Matches,ObsCat)->refine(R,Matches,ObsCat,10).
refine(R,_,_,0)->R;
refine(R,Matches,{Obs,Cat}=Data,N)->
    {H,G}=lists:foldl(fun({_Err,O,C},{H0,G0})->
        {X,Y,Z}=P=mv(R,element(C,Cat)), B=element(O,Obs),
        H1={{1-X*X,-X*Y,-X*Z},{-Y*X,1-Y*Y,-Y*Z},{-Z*X,-Z*Y,1-Z*Z}},
        {madd(H0,H1),add(G0,cross(P,B))}
    end, {{{0.0,0.0,0.0},{0.0,0.0,0.0},{0.0,0.0,0.0}},{0.0,0.0,0.0}},Matches),
    W=solve3(H,G), case norm(W)<1.0e-12 of true->R;false->refine(mm(rod(W),R),Matches,Data,N-1) end.
madd({A,B,C},{D,E,F})->{add(A,D),add(B,E),add(C,F)}.
solve3(H,G)->
    {A,B,C}=transpose(H), D=dot(A,cross(B,C)),
    case abs(D)<1.0e-12 of true->{0.0,0.0,0.0};false->
        {dot(G,cross(B,C))/D,dot(A,cross(G,C))/D,dot(A,cross(B,G))/D} end.
json_matrix({A,B,C})->[tuple_to_list(V)||V<-[A,B,C]].
