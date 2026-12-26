%% Pure, offline Apitor lessons. No device session, timer or payment is needed.
-module(erm_robotics_kit).
-export([lessons/0, catalogue/0, guide/1, validate/1, simulate/1, gherkin/1, step/1, block/1]).

-type block() :: {led, off | red | yellow | green | blue} | {wait,500..2000}
               | {motor,1..2,1..2,1..3,500..1000} | stop.
-type lesson() :: {atom(), string(), string(), [block()]}.
-type invalid() :: {error,unsafe_plan}.

-spec lessons() -> [lesson()].
lessons() ->
    [{traffic,"Traffic lights","Which light comes after yellow?",
      [{led,red},{wait,500},{led,yellow},{wait,500},{led,green}]},
     {pulse,"Motor pulse","Which motor gets a turn? What happens to the other one?",
      [{motor,1,1,1,500}]},
     {reverse,"Reversing","Will the second pulse undo the first one?",
      [{motor,1,1,1,500},{motor,1,2,1,500}]},
     {speed,"Speed comparison","Which pulse adds more units to motor 1?",
      [{motor,1,1,1,500},{motor,1,1,2,500}]},
     {timing,"Time comparison","What happens when the second pulse lasts twice as long?",
      [{motor,1,1,1,500},{motor,1,1,1,1000}]},
     {wheels,"Wheel mapping","Do the two motors finish with the same total?",
      [{motor,1,1,1,500},{motor,2,1,1,500}]},
     {gears,"Gear ratio","What happens if the driven gear has twice as many teeth?",
      [{motor,1,1,1,500}]},
     {friction,"Friction","Will a loose wheel roll farther on paper or cloth?",
      [stop]},
     {signals,"Signal code","Which two colours flash before the light goes out?",
      [{led,blue},{wait,500},{led,red},{wait,500},{led,off}]},
     {repeat,"Repeatability","How many times does motor 2 get the same pulse?",
      [{motor,2,1,1,500},{wait,500},{motor,2,1,1,500}]}].

-spec catalogue() -> {[lesson()], ecai | local | mixed}.
catalogue() ->
    %% Probe once when the lab opens. A missing optional app must not trigger
    %% a new code-path search for every prefix during stepped playback.
    _ = code:ensure_loaded(damage_robotics_plan),
    Rows = try ecai_robotics_lessons:all() catch _:_ -> [] end,
    {Lessons,Source}=merge_lessons(Rows),
    %% Older ECAI prompts include powered tests. Keep Junior questions
    %% matched to the offline plans while retaining provider order and titles.
    Local=lessons(),
    {[junior_prompt(L,Local) || L<-Lessons],Source}.

junior_prompt({Id,Title,_,Plan}=Row,Local) ->
    case lists:keyfind(Id,1,Local) of
        {Id,_,Question,Plan} -> {Id,Title,Question,Plan};
        _ -> Row
    end.

%% Preserve the provider's display order and the first valid row for each ID.
merge_lessons(Rows) when is_list(Rows), length(Rows) > 0 ->
    {Reversed,Seen} = lists:foldl(fun add_lesson/2, {[],#{}}, Rows),
    Missing = [L || {Id,_,_,_}=L <- lessons(), not maps:is_key(Id,Seen)],
    case {Reversed,Missing} of
        {[],_} -> {Missing,local};
        {_,[]} -> {lists:reverse(Reversed),ecai};
        _ -> {lists:reverse(Reversed,Missing),mixed}
    end;
merge_lessons(_) -> {lessons(),local}.

add_lesson({Id,Title,Question,Plan}, {Acc,Seen}=State)
  when is_atom(Id), Id =/= undefined, not is_map_key(Id,Seen) ->
    case {text(Title),text(Question),validate(Plan)} of
        {{ok,T},{ok,Q},ok} -> {[{Id,T,Q,Plan}|Acc],Seen#{Id=>true}};
        _ -> State
    end;
add_lesson(_,State) -> State.

text(Value) ->
    try unicode:characters_to_list(Value) of
        Chars when is_list(Chars), length(Chars) =< 512 ->
            case io_lib:printable_unicode_list(Chars) andalso string:trim(Chars) =/= [] of
                true -> {ok,Chars};
                false -> invalid
            end;
        _ -> invalid
    catch error:badarg -> invalid end.

-spec guide(atom()) -> #{goal := string(), try_next := string(), observe := string()}.
guide(traffic) ->
    guide("Make an Apitor traffic light. Say the colours in order.",
          "Change the first wait to 1000 ms. Which light stays on longer?",
          "Follow each wait back to the colour just before it.");
guide(pulse) ->
    guide("Find the motor that gets a half-second pulse.",
          "Change only motor 1 to motor 2. Which total changes?",
          "On a powered-off Apitor, trace the wire from port 1 to its motor.");
guide(reverse) ->
    guide("See how a pulse in direction 2 takes units away.",
          "Change only the second direction to 1. Predict the new total.",
          "Can the total be zero even though two pulses ran?");
guide(speed) ->
    guide("Compare speeds 1 and 2 over the same half-second.",
          "Change only the second speed to 3. How many extra units appear?",
          "The model multiplies speed by time. Units do not count real turns.");
guide(timing) ->
    guide("Compare a 500 ms pulse with a 1000 ms pulse at the same speed.",
          "Make the second pulse 500 ms too. How much time do you save?",
          "Compare the timer with the total for motor 1.");
guide(wheels) ->
    guide("Find the turn for each motor in the Apitor plan.",
          "Change only motor 2 to direction 2. Which total goes below zero?",
          "With power off, trace each motor wire. Which port leads to each wheel?");
guide(gears) ->
    guide("Find out what a motor pulse can tell you about gears.",
          "On paper, swap the driven gear for a bigger one. Keep the driver the same.",
          "Count teeth on loose Apitor gears. The model only tracks motor units.");
guide(friction) ->
    guide("Start with Stop. Does this model know what surface a wheel is on?",
          "Roll a loose Apitor wheel by hand on paper, then cloth. Use the same push.",
          "Where does it roll farther? The model has no surface or friction setting.");
guide(signals) ->
    guide("Make a light code. Let blue mean hello and red mean goodbye.",
          "Change only the red light to green. What could the new message mean?",
          "Can a friend read both colours even though the last light is off?");
guide(repeat) ->
    guide("Spot the matching pulses on either side of the pause.",
          "Change only the wait to 1000 ms. Will motor 2 gain any extra units?",
          "Compare the timer and the motor total before and after the change.");
guide(_) ->
    guide("Predict what the Apitor blocks will do in order.",
          "Change just one block. What do you expect to change?",
          "Compare the light, timer and motor totals with your prediction.").

guide(Goal,Next,Observe) -> #{goal=>Goal,try_next=>Next,observe=>Observe}.

%% Keep the same limits even in an ERM-only installation. Reject unknown
%% blocks before calling an optional Damage module or formatting any text.
-spec validate(term()) -> ok | invalid().
validate(Plan) when is_list(Plan), length(Plan) > 0, length(Plan) =< 16 ->
    case lists:all(fun valid/1,Plan) andalso duration(Plan) =< 10000 of
        true -> ok;
        false -> {error,unsafe_plan}
    end;
validate(_) -> {error,unsafe_plan}.

valid({led,C}) -> lists:member(C,[off,red,yellow,green,blue]);
valid({motor,M,D,S,T}) ->
    (M =:= 1 orelse M =:= 2) andalso (D =:= 1 orelse D =:= 2) andalso
    is_integer(S) andalso S >= 1 andalso S =< 3 andalso
    is_integer(T) andalso T >= 500 andalso T =< 1000;
valid({wait,T}) -> is_integer(T) andalso T >= 500 andalso T =< 2000;
valid(stop) -> true;
valid(_) -> false.

duration(Plan) -> lists:sum([millis(B) || B <- Plan]).
millis({wait,T}) -> T;
millis({motor,_,_,_,T}) -> T;
millis(_) -> 0.

%% Only simulation consults the optional backend. Editing blocks and
%% constructing the corresponding scenario work entirely inside ERM.
-spec simulate(term()) -> {ok,map()} | invalid().
simulate(Plan) ->
    case validate(Plan) of
        ok ->
            case erlang:function_exported(damage_robotics_plan,simulate,1) of
                true -> run(Plan,fun damage_robotics_plan:simulate/1);
                false -> run(Plan,fun(_) -> unavailable end)
            end;
        Error -> Error
    end.

%% Bind the result to this plan, discard foreign fields and never display a
%% physical claim. Keep an explicit rejection from a stricter simulator.
run(Plan,Simulator) ->
    Trace=Plan++[stop],
    Ms=duration(Plan),
    Led=lists:foldl(fun({led,C},_) -> C; (_,C) -> C end,off,Plan),
    Base=#{evidence=>simulated,physical_verified=>false,trace=>Trace,
           duration_ms=>Ms,motors=>stopped,led=>Led},
    Result=try Simulator(Plan) catch _:_ -> unavailable end,
    case Result of
        {ok,#{evidence:=simulated,physical_verified:=false,trace:=Trace,
              duration_ms:=Ms,motors:=stopped,led:=Led,wheel_units:=#{1:=A,2:=B}}}
          when is_integer(A), is_integer(B), abs(A)+abs(B) =< 3*Ms ->
            {ok,Base#{wheel_units=>#{1=>A,2=>B}}};
        {error,_} -> {error,unsafe_plan};
        _ ->
            Units=lists:foldl(fun advance/2,#{1=>0,2=>0},Plan),
            {ok,Base#{wheel_units=>Units}}
    end.

%% Signed speed x milliseconds. These are neither measured turns nor distance.
advance({motor,M,D,S,T},Units) ->
    Change=case D of 1 -> S*T; 2 -> -S*T end,
    Units#{M:=maps:get(M,Units)+Change};
advance(_,Units) -> Units.

-spec gherkin(term()) -> {ok,binary()} | invalid().
gherkin(Plan) ->
    case validate(Plan) of
        ok ->
            Text=iolist_to_binary(["Feature: ECAI robotics experiment\n",
                                   "  Scenario: Simulate my blocks\n",
                                   "    Given a simulated Apitor lab\n",
                                   [["    ",local_step(B),"\n"] || B <- Plan],
                                   "    Then the simulated Apitor motors are stopped\n"]),
            {ok,Text};
        Error -> Error
    end.

-spec step(term()) -> iolist() | invalid().
step(B) ->
    case valid(B) of
        true -> local_step(B);
        false -> {error,unsafe_plan}
    end.

local_step({led,C}) -> io_lib:format("When I set Apitor lights to \"~s\"",[atom_to_list(C)]);
local_step({motor,M,D,S,T}) ->
    io_lib:format("When I pulse Apitor motor ~B direction ~B speed ~B for ~B ms",[M,D,S,T]);
local_step({wait,T}) -> io_lib:format("When I wait in the robotics lab for ~B ms",[T]);
local_step(stop) -> "When I stop Apitor motors".

-spec block(term()) -> string().
block(B) ->
    case valid(B) of
        true -> short_block(B);
        false -> "Invalid block"
    end.

short_block({led,C}) -> "Light " ++ atom_to_list(C);
short_block({motor,M,D,S,T}) ->
    lists:flatten(io_lib:format("Motor ~B  dir ~B  speed ~B  ~B ms",[M,D,S,T]));
short_block({wait,T}) -> "Wait " ++ integer_to_list(T) ++ " ms";
short_block(stop) -> "Stop motors".

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

lessons_test() ->
    Rows=lessons(),
    ?assertEqual([traffic,pulse,reverse,speed,timing,wheels,gears,friction,signals,repeat],
                 [Id || {Id,_,_,_} <- Rows]),
    lists:foreach(fun({Id,_,_,Plan}) ->
        #{goal:=Goal,try_next:=Next,observe:=Observe}=guide(Id),
        lists:foreach(fun(Line) ->
            ?assert(length(Line)>0 andalso length(Line)=<85),
            ?assert(lists:all(fun(C) -> is_integer(C) andalso C>=32 andalso C=<126 end,Line))
        end,[Goal,Next,Observe]++[block(B) || B <- Plan]),
        ?assertEqual(ok,validate(Plan)),
        {ok,Sim}=simulate(Plan),
        ?assertMatch(#{physical_verified:=false,evidence:=simulated,motors:=stopped},Sim),
        ?assertEqual(Plan++[stop],maps:get(trace,Sim)),
        {ok,Feature}=gherkin(Plan),
        ?assertMatch({_,_},binary:match(Feature,<<"Given a simulated Apitor lab">>))
    end,Rows).

catalogue_fallback_test() ->
    Rows=lessons(),
    ?assertEqual({Rows,local},merge_lessons([])),
    ?assertEqual({Rows,local},merge_lessons({error,missing})),
    ?assertEqual({Rows,ecai},merge_lessons(Rows)),
    ?assertEqual({Rows,local},merge_lessons([bad,{pulse,"","Hi?",[stop]},
        {traffic,"Colour",<<255>>,[stop]},{wheels,"Wheel","Which?",[{motor,3,1,1,500}]}])),
    {Mixed,mixed}=merge_lessons([{pulse,<<"My pulse">>,"How long?",[stop]},
                                 {pulse,"Duplicate","Again?",[stop]}]),
    ?assertEqual([{pulse,"My pulse","How long?",[stop]}|lists:keydelete(pulse,1,Rows)],Mixed).

validation_test() ->
    ?assertEqual(ok,validate(lists:duplicate(16,stop))),
    ?assertEqual(ok,validate(lists:duplicate(5,{wait,2000}))),
    ?assertEqual(ok,validate([{motor,1,1,1,500},{motor,2,2,3,1000}])),
    Bad=[[],bad,[stop|bad],lists:duplicate(17,stop),lists:duplicate(5,{wait,2000})++[{wait,500}],
         [{led,purple}],[{wait,499}],[{wait,2001}],[{wait,500.0}],
         [{motor,3,1,1,500}],[{motor,1,3,1,500}],[{motor,1,1,0,500}],
         [{motor,1,1,4,500}],[{motor,1,1,2.0,500}],[{motor,1,1,1,499}],
         [{motor,1,1,1,1001}],[{loop,stop}]],
    lists:foreach(fun(P) ->
        ?assertEqual({error,unsafe_plan},validate(P)),
        ?assertEqual({error,unsafe_plan},simulate(P)),
        ?assertEqual({error,unsafe_plan},gherkin(P))
    end,Bad),
    ?assertEqual({error,unsafe_plan},step({led,<<"bad">>})).

motor_units_test() ->
    Plan=[{led,red},{motor,1,1,3,500},{wait,500},{motor,2,2,1,500},
          {motor,1,2,3,500},{led,green}],
    ?assertMatch({ok,#{duration_ms:=2000,led:=green,wheel_units:=#{1:=0,2:=-500}}},
                 simulate(Plan)).

gherkin_test() ->
    Plan=[{led,blue},{wait,500},{motor,2,2,3,1000},stop],
    ?assertEqual({ok,<<"Feature: ECAI robotics experiment\n"
                       "  Scenario: Simulate my blocks\n"
                       "    Given a simulated Apitor lab\n"
                       "    When I set Apitor lights to \"blue\"\n"
                       "    When I wait in the robotics lab for 500 ms\n"
                       "    When I pulse Apitor motor 2 direction 2 speed 3 for 1000 ms\n"
                       "    When I stop Apitor motors\n"
                       "    Then the simulated Apitor motors are stopped\n">>},gherkin(Plan)),
    [?assertEqual(local_step(B),step(B)) || B <- Plan].

incompatible_module_test() ->
    Plan=[{motor,1,2,2,500}],
    {ok,Local}=run(Plan,fun(_) -> error(undef) end),
    ?assertMatch(#{wheel_units:=#{1:=-1000,2:=0},physical_verified:=false},Local),
    [ ?assertEqual({ok,Local},run(Plan,fun(_) -> {ok,Wrong} end))
      || Wrong <- [#{},Local#{physical_verified=>true},Local#{motors=>running},
                   Local#{trace=>[]},Local#{duration_ms=>1},Local#{wheel_units=>#{1=>a,2=>0}}] ],
    ?assertEqual({error,unsafe_plan},run(Plan,fun(_) -> {error,unsafe_plan} end)).

%% Compare the standalone path directly with Damage when running in the
%% umbrella repository. The ERM-only test suite needs neither sibling app.
damage_parity_test_() ->
    case code:ensure_loaded(damage_robotics_plan) of
        {module,damage_robotics_plan} ->
            [?_test(begin
                ?assertEqual(damage_robotics_plan:validate(P),validate(P)),
                ?assertEqual(damage_robotics_plan:simulate(P),run(P,fun(_) -> unavailable end)),
                ?assertEqual(damage_robotics_plan:gherkin(P),gherkin(P)),
                [?assertEqual(damage_robotics_plan:step(B),step(B)) || B <- P]
            end) || {_,_,_,P} <- lessons()];
        _ -> []
    end.
-endif.
