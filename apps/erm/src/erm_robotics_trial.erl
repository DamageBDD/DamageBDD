%% One independent experiment per lesson. All times and motor units are symbolic.
-module(erm_robotics_trial).
-export([new/1, edit/2, play/2, advance/1, stop/1, record/1, duration/1, measurement/1]).

new({Id,Title,Question,Plan}) ->
    #{id=>Id,title=>Title,question=>Question,starter=>Plan,plan=>Plan,
      history=>[],pick=>0,replace=>false,speed=>1,direction=>1,ms=>500,
      prediction=><<>>,observation=><<>>,kind=>simulation,values=>{<<>>,<<>>},previous=>undefined,
      transport=>undefined,phase=>ready,cursor=>0,result=>undefined,display=>empty(),saved=>false}.

empty() -> #{duration_ms=>0,led=>off,wheel_units=>#{1=>0,2=>0}}.

duration(Plan) -> lists:sum([case B of {motor,_,_,_,T}->T; {wait,T}->T; _->0 end || B<-Plan]).

%% A completed run belongs to one plan and prediction only. Keep a baseline
%% for comparison. Untouched drafts can be resumed when changing lessons.
fresh(#{phase:=done,result:=R}=S) ->
    (stop(S))#{transport:=undefined,previous:=R,prediction:= <<>>,observation:= <<>>,kind:=simulation,values:={<<>>,<<>>},saved:=false};
fresh(S) -> (stop(S))#{saved:=false}.

edit(_,#{phase:=running}) -> {error,busy};
edit({pick,I},#{plan:=P}=S) when is_integer(I), I>=0, I<length(P) ->
    Options=case lists:nth(I+1,P) of
        {motor,_,D,V,Ms} -> #{direction=>D,speed=>V,ms=>Ms};
        {wait,Ms} when Ms=:=500; Ms=:=1000 -> #{ms=>Ms};
        _ -> #{}
    end,
    {ok,maps:merge(S#{pick:=I},Options)};
edit(speed,#{speed:=N}=S) -> {ok,S#{speed:=N rem 3+1}};
edit(direction,#{direction:=D}=S) -> {ok,S#{direction:=3-D}};
edit(time,#{ms:=T}=S) -> {ok,S#{ms:=case T of 500->1000; _->500 end}};
edit(replace,#{plan:=[_|_],replace:=R}=S) -> {ok,S#{replace:=not R}};
edit({motor,M},#{direction:=D,speed:=V,ms:=T}=S) -> edit({add,{motor,M,D,V,T}},S);
edit(wait,#{ms:=T}=S) -> edit({add,{wait,T}},S);
edit({add,B},#{replace:=true,pick:=I,plan:=P}=S) when I>=0,I<length(P) ->
    {L,[_|R]}=lists:split(I,P),
    commit(L++[B|R],I,S);
edit({add,B},#{plan:=P}=S) -> commit(P++[B],length(P),S);
edit(delete,#{pick:=I,plan:=P}=S) when I>=0,I<length(P) ->
    {L,[_|R]}=lists:split(I,P),
    commit(L++R,min(I,length(P)-2),S);
edit({move,D},#{pick:=I,plan:=P}=S)
  when (D=:=1 orelse D=:= -1),I>=0,I<length(P),I+D>=0,I+D<length(P) ->
    {L,[A,B|R]}=lists:split(min(I,I+D),P),
    commit(L++[B,A|R],I+D,S);
edit(clear,S) -> commit([],-1,S);
edit(reset,#{starter:=P}=S) -> commit(P,0,S);
edit(again,S) -> {ok,fresh(S)};
edit(undo,#{history:=[{Plan,I}|Tail]}=S) ->
    {ok,(fresh(S))#{plan:=Plan,pick:=I,history:=Tail,replace:=false}};
edit(_,_) -> {error,unavailable}.

commit(P,I,#{plan:=P}=S) -> {ok,S#{pick:=I,replace:=false}};
commit(P,I,#{plan:=Old,pick:=J,history:=H}=S) ->
    case P=:=[] orelse erm_robotics_kit:validate(P)=:=ok of
        true -> {ok,(fresh(S))#{plan:=P,pick:=I,replace:=false,
                                history:=[{Old,J}|lists:sublist(H,31)]}};
        false -> {error,limit}
    end.

stop(S) -> S#{phase:=ready,result:=undefined,cursor:=0,display:=empty(),replace:=false}.

%% A single outstanding timer drives Run. Step is user-paced. A prefix never
%% becomes a saveable result, including during the final timed motor pulse.
play(_,#{phase:=running}) -> {error,busy};
play(_,#{plan:=[]}) -> {error,empty};
play(Mode,#{plan:=P}=S) when Mode=:=step; Mode=:=run ->
    case erm_robotics_kit:validate(P) of
        ok ->
            Initial=case maps:get(phase,S) of done->fresh(S); _->S end,
            advance(Initial#{phase:=case Mode of step->paused; run->running end,replace:=false});
        _ -> {error,limit}
    end.

advance(#{phase:=Phase,cursor:=C,plan:=P}=S) when Phase=:=running; Phase=:=paused ->
    I=min(length(P),C+1),
    case erm_robotics_kit:simulate(lists:sublist(P,I)) of
        {ok,R} ->
            Next=S#{cursor:=I,display:=R,pick:=I-1},
            case {Phase,I=:=length(P),C=:=I} of
                {paused,true,_} -> {done,Next#{phase:=done,result:=R}};
                {running,_,true} -> {done,Next#{phase:=done,result:=R}};
                {paused,_,_} -> {paused,Next};
                {running,_,_} -> {after_ms,delay(lists:nth(I,P)),Next}
            end;
        _ -> {error,limit}
    end;
advance(_) -> {error,unavailable}.

%% Instant light and stop blocks get a visible frame without changing model time.
delay({wait,T}) -> T;
delay({motor,_,_,_,T}) -> T;
delay(_) -> 300.

record(#{phase:=done,plan:=P,result:=R,observation:=O,prediction:=Pred}=S)
  when is_map(R),is_binary(O),is_binary(Pred),byte_size(O)=<4096,byte_size(Pred)=<4096 ->
    case {string:trim(O),measurement(S)} of
        {<<>>,_} -> {error,observation};
        {_,invalid} -> {error,measurement};
        {_,Reading} ->
            case {erm_robotics_kit:simulate(P),erm_robotics_kit:gherkin(P)} of
                {{ok,R},{ok,G}} -> {ok,(maps:with([id,title,prediction,observation,kind,plan,result,transport],S))#{gherkin=>G,measurement=>Reading}};
                _ -> {error,stale}
            end
    end;
record(#{phase:=done}) -> {error,too_long};
record(_) -> {error,unfinished}.

%% Two optional, learner-entered measurements. The simulation has no gear
%% geometry or surface model. Never derive these numbers from motor units.
measurement(#{kind:=manual,id:=Id,values:={A,B}}) when Id=:=gears; Id=:=friction ->
    case {number(A),number(B)} of
        {blank,blank} -> none;
        {X,Y} when Id=:=gears, is_integer(X),X>0,is_integer(Y),Y>0 ->
            fmt("~B driving teeth, ~B driven. One input turn gives ~.2f output turns.",[X,Y,X/Y]);
        {X,Y} when Id=:=friction,is_integer(X),is_integer(Y) ->
            Diff=case X-Y of
                0 -> "Equal distances.";
                D when D>0 -> integer_to_list(D)++" cm farther on paper.";
                D -> integer_to_list(-D)++" cm farther on cloth."
            end,
            fmt("Paper ~B cm, cloth ~B cm. ~s",[X,Y,Diff]);
        _ -> invalid
    end;
measurement(_) -> none.

fmt(F,A) -> iolist_to_binary(io_lib:format(F,A)).
number(<<>>) -> blank;
number(B) when is_binary(B),byte_size(B)=<4 ->
    case lists:all(fun(C)->C>=$0 andalso C=<$9 end,binary_to_list(B)) of
        true -> binary_to_integer(B);
        false -> invalid
    end;
number(_) -> invalid.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").
sample() -> new(hd(erm_robotics_kit:lessons())).
run_end({after_ms,_,S}) -> run_end(advance(S));
run_end({done,S}) -> S.
all_lessons_test() ->
    lists:foreach(fun({_,_,_,P}=Row) ->
        {ok,R}=erm_robotics_kit:simulate(P),
        Finished=run_end(play(run,new(Row))),
        ?assertEqual(R,maps:get(result,Finished)),
        ?assertEqual(duration(P),maps:get(duration_ms,R)),
        ?assertMatch({ok,#{result:=R}},record(Finished#{observation:= <<"Worked">>}))
    end,erm_robotics_kit:lessons()).
abort_test() ->
    {after_ms,_,First}=play(run,sample()),
    ?assertEqual({error,busy},edit(clear,First)),
    Halted=stop(First),
    ?assertEqual({error,unavailable},advance(Halted)),
    ?assertEqual({error,unfinished},record(Halted)),
    ?assertEqual(maps:get(plan,sample()),maps:get(plan,Halted)).
edit_test() ->
    {ok,A}=edit(clear,sample()), ?assertEqual({error,empty},play(run,A)),
    {ok,B}=edit(speed,A), {ok,C}=edit(direction,B), {ok,D}=edit(time,C),
    {ok,E}=edit({motor,2},D),?assertEqual([{motor,2,2,2,1000}],maps:get(plan,E)),
    {ok,F}=edit(wait,E), {ok,G}=edit({move,-1},F),
    ?assertEqual([{wait,1000},{motor,2,2,2,1000}],maps:get(plan,G)),
    {ok,H}=edit(replace,G), {ok,J}=edit({add,{led,red}},H),
    {ok,K}=edit(delete,J), ?assertEqual(maps:get(plan,E),maps:get(plan,K)),
    {ok,L}=edit(undo,K), ?assertEqual(maps:get(plan,J),maps:get(plan,L)),
    {ok,M}=edit(reset,L), ?assertEqual(maps:get(plan,sample()),maps:get(plan,M)).
step_then_run_test() ->
    {paused,A}=play(step,sample()),?assertMatch(#{display:=#{led:=red},result:=undefined},A),
    ?assertEqual({error,unfinished},record(A)),
    {after_ms,500,B}=play(run,A),
    S=run_end(advance(B)), ?assertMatch(#{result:=#{led:=green,duration_ms:=1000}},S),
    ?assertEqual({error,observation},record(S)),
    ?assertEqual({error,stale},record(S#{observation:= <<"Test">>,plan:=[stop]})),
    {ok,T}=edit(wait,S),
    ?assertMatch(#{previous:=#{led:=green},result:=undefined},T),
    ?assertEqual({error,unfinished},record(T)).
measurement_test() ->
    Gear=run_end(play(run,new(lists:keyfind(gears,1,erm_robotics_kit:lessons())))),
    S=Gear#{kind:=manual,values:={<<"12">>,<<"24">>},observation:= <<"Bigger gear turns less">>},
    {ok,#{measurement:=M}}=record(S),
    ?assertMatch({_,_},binary:match(M,<<"0.50">>)),
    ?assertEqual(none,measurement(S#{kind:=simulation})),
    ?assertEqual({error,measurement},record(S#{values:={<<"5">>,<<"0">>}})),
    ?assertEqual(invalid,measurement(S#{values:={<<"x">>,<<"2">>}})),
    ?assertEqual(invalid,measurement(S#{values:={<<"12">>,<<>>}})),
    ?assertEqual(<<"Paper 12 cm, cloth 24 cm. 12 cm farther on cloth.">>,measurement(S#{id:=friction})),
    {ok,Again}=edit(again,S),
    ?assertEqual(none,measurement(Again)).
limits_test() ->
    {ok,Start}=edit(clear,sample()),
    Max=lists:foldl(fun(_,S)->{ok,T}=edit(wait,S),T end,Start,lists:seq(1,16)),
    ?assertEqual({error,limit},edit(wait,Max)),
    ?assertEqual({error,limit},edit({add,{motor,3,1,1,500}},Start)).
-endif.
