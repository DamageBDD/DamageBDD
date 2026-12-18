%% One desktop window and one active workout per local program.
-module(erm_gym).
-behaviour(gen_server).
-export([show/0, start_link/0, close/0, status/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, format_status/1]).

show() ->
    case whereis(?MODULE) of
        undefined ->
            case prepare_gtk() of
                ok -> start_window();
                Error -> Error
            end;
        Pid -> gen_server:call(Pid,show)
    end.

prepare_gtk() ->
    try
        case whereis(gtkgs) of
            undefined -> {ok,_} = erm_sup:start_gtknode4_on_demand();
            _ -> ok
        end,
        gtknode4:await_ready(5000)
    catch _:_ -> {error, gtk_unavailable} end.

start_window() ->
    Result = case whereis(erm_sup) of
        undefined -> gen_server:start({local,?MODULE},?MODULE,[],[]);
        Sup -> supervisor:start_child(Sup, #{id => ?MODULE, restart => temporary,
                                              start => {?MODULE,start_link,[]}})
    end,
    case Result of
        {error,{already_started,Pid}} -> gen_server:call(Pid,show);
        Other -> Other
    end.

start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).
close() ->
    case whereis(?MODULE) of undefined -> ok; P -> gen_server:stop(P) end.
status() ->
    case whereis(?MODULE) of undefined -> #{open => false}; P -> gen_server:call(P,status) end.

init([]) ->
    process_flag(sensitive,true),
    process_flag(trap_exit,true),
    case erm_gym_program:load() of
        {ok,#{id := Id} = Program} ->
            case erm_gym_store:open(Id) of
                {ok,Store,M} ->
                    case erm_gym_editor:restore(Program,M) of
                        {ok,Current} -> open(Current,Store,M);
                        {error,R} -> {stop,R}
                    end;
                {error,R} -> {stop,R}
            end;
        {error,R} -> {stop,{gym_program,R}}
    end.

open(Program,Store,M) ->
    {View, Model, Rest} = case maps:get(active,M) of
        undefined -> {plan,M,90};
        A -> {live,M#{active := A#{paused := true}},maps:get(rest,A)}
    end,
    S = #{program => Program, model => Model, store => Store, coach => <<>>,
          view => View, page => 1, rest => Rest, rev => 0, anchor => now_mono(),
          monitor => monitor(process,gtkgs:server())},
    try
        ok = erm_gym_ui:open(),
        Ready = draw(S),
        ok = gtkgs:config(gym_window,{show,true}),
        {ok,schedule(Ready)}
    catch
        Class:Reason:Stack ->
            erm_gym_ui:close(),
            erlang:raise(Class,Reason,Stack)
    end.

handle_call(show, _, S) ->
    ok = gtkgs:config(gym_window,{show,true}),
    {reply,{ok,self()},S};
handle_call(status, _, #{view := V, model := #{active := A, mode := Mode, history := H}} = S) ->
    Info = case A of
        undefined -> #{};
        _ -> maps:merge(erm_gym_session:counts(A), maps:with([index,paused,remaining,elapsed],A))
    end,
    {reply,Info#{open => true, view => V, mode => Mode, sessions => length(H)},S};
handle_call(_, _, S) -> {reply,{error,unsupported},S}.

handle_cast(_, S) -> {noreply,S}.

handle_info({gtkgs,gym_window,E,_,_}, S) when E =:= destroy; E =:= hidden ->
    {stop,normal,S};
handle_info({'DOWN',Mon,process,_,_}, #{monitor := Mon} = S) -> {stop,normal,S};
%% Rebuilding a screen gives it a new generation. Two fast taps on Log
%% cannot log a second set after the cursor has moved.
handle_info({gtkgs,_,click,{Rev,Action},_}, #{rev := Rev} = S) ->
    {noreply,dispatch(Action,S)};
handle_info({gtkgs,_,change,{Rev,field},_}, #{rev := Rev,view := planner} = S) ->
    %% Planner fields are saved together when the form is submitted.
    {noreply,S};
handle_info({gtkgs,_,change,{Rev,field},_}, #{rev := Rev} = S) ->
    %% Snapshot the *current* native text, never a delayed change event.
    Ref = make_ref(),
    erlang:send_after(400,self(),{draft,Rev,Ref}),
    {noreply,S#{draft_ref => Ref}};
handle_info({draft,Rev,Ref}, #{rev := Rev,draft_ref := Ref} = S) ->
    {noreply,checkpoint(S)};
handle_info({gtkgs,Name,keypress,{Rev,field},['Return',_]}, #{rev := Rev} = S) ->
    {noreply,enter(Name,S)};
handle_info({timeout,Ref,clock}, #{clock := Ref} = S) ->
    T = schedule(tick(S)),
    case T of
        #{model := #{active := undefined}} -> ok;
        #{view := live, model := #{active := A}} -> erm_gym_ui:clock(A);
        _ -> ok
    end,
    {noreply,T};
handle_info(_, S) -> {noreply,S}.

enter(gym_plan_search,#{view := planner} = S) -> dispatch(find_movement,S);
enter(gym_plan_name,S) -> gtkgs:config(gym_plan_sets,{setfocus,true}), S;
enter(gym_plan_sets,S) -> gtkgs:config(gym_plan_reps,{setfocus,true}), S;
enter(gym_plan_reps,S) -> gtkgs:config(gym_plan_load,{setfocus,true}), S;
enter(gym_plan_load,S) -> gtkgs:config(gym_plan_rpe,{setfocus,true}), S;
enter(gym_plan_rpe,S) -> gtkgs:config(gym_plan_cue,{setfocus,true}), S;
enter(Name,#{view := planner,editor := #{screen := {form,_}}} = S)
        when Name =:= gym_plan_cue; Name =:= gym_plan_note; Name =:= gym_plan_cycle ->
    dispatch(save_form,S);
enter(gym_reps,S) -> gtkgs:config(gym_load,{setfocus,true}), S;
enter(gym_load,S) -> gtkgs:config(gym_rpe,{setfocus,true}), S;
enter(gym_rpe,S) -> gtkgs:config(gym_note,{setfocus,true}), S;
enter(gym_note,S) -> dispatch(log,S);
enter(_,S) -> S.

now_mono() -> erlang:monotonic_time(second).
%% Only the latest timer can advance the active session.
schedule(S) ->
    case maps:get(clock,S,undefined) of
        undefined -> ok;
        Old -> erlang:cancel_timer(Old)
    end,
    case running(maps:get(model,S)) of
        true -> S#{clock => erlang:start_timer(1000,self(),clock)};
        false -> maps:remove(clock,S)
    end.

tick(#{anchor := Then, model := #{active := A} = M} = S) ->
    Now = now_mono(),
    %% Time spent reviewing the log is outside the training interval.
    Delta = case maps:get(view,S) of
        review -> 0;
        discard -> 0;
        _ -> Now-Then
    end,
    S#{anchor := Now, model := M#{active := erm_gym_session:tick(A,Delta)}}.

draw(#{rev := Rev} = S) ->
    Next = S#{rev := Rev+1},
    ok = erm_gym_ui:draw(Next),
    Next.

dispatch(Action, S0) ->
    S = tick(S0),
    case capture(S) of
        {ok,Captured} -> action(Action,Captured);
        {error,R} -> warn(R,S)
    end.

%% A closing GTK window can disappear between a queued change and the read.
capture(S) ->
    try read_fields(S) catch error:{entry_unavailable,_} -> {error,entry_unavailable} end.

read_fields(#{view := plan,model := #{mode := coach}} = S) ->
    {ok,S#{coach := erm_gym_ui:text(gym_coach)}};
read_fields(#{view := live,model := #{active := A}} = S) ->
    case not maps:get(paused,A) andalso erm_gym_session:editable(erm_gym_session:current(A)) of
        true ->
            D = #{reps => erm_gym_ui:text(gym_reps),load => erm_gym_ui:text(gym_load),
                  rpe => erm_gym_ui:text(gym_rpe),note => erm_gym_ui:text(gym_note)},
            update({draft,D},S);
        false -> {ok,S}
    end;
read_fields(#{view := review} = S) -> update({summary,erm_gym_ui:text(gym_summary)},S);
read_fields(S) -> {ok,S}.

update(Op, #{model := #{active := A} = M} = S) ->
    case erm_gym_session:step(Op,A) of
        {ok,Next} -> {ok,S#{model := M#{active := Next}}};
        Error -> Error
    end.

checkpoint(S) ->
    case capture(S) of
        {ok,#{model := M} = Next} when M =/= map_get(model,S) ->
            case erm_gym_store:save(maps:get(store,S),M) of
                ok -> Next;
                {error,R} -> warn(R,S)
            end;
        {ok,Next} -> Next;
        {error,R} -> warn(R,S)
    end.

action(appearance,#{view := plan} = S) ->
    case erm_appearance:show() of
        ok -> S;
        _ -> warn(appearance_unavailable,S)
    end;
action(edit_plan,#{view := plan,model := #{active := undefined}} = S) ->
    draw(erm_gym_editor:open(S));
action(Action,#{view := planner,model := M,store := Store} = S) ->
    case erm_gym_editor:step(Action,S) of
        {error,R} -> warn(R,S);
        {notice,R,Next} -> warn(R,draw(Next));
        #{model := M} = Next -> draw(Next);
        #{model := Updated} = Next ->
            %% Apply both the published cycles and their selection only
            %% after the state file has been written successfully.
            case erm_gym_store:save(Store,Updated) of
                ok -> draw(Next);
                {error,R} -> warn(R,S)
            end
    end;
action({effort,N}, #{view := live} = S) when is_integer(N), N >= 1, N =< 10 ->
    ok = gtkgs:config(gym_rpe,{text,integer_to_binary(N)}),
    checkpoint(S);
action(guide, #{view := V} = S) -> navigate(guide,S#{back => V});
action(back, #{back := V} = S) -> navigate(V,S);
action({page,P}, S) -> draw(S#{page := P});
action(plan, S) -> draw(S#{view := plan});
action(history, S) -> draw(S#{view := history,page := 1});
action({record,N}, S) -> draw(S#{view := {record,N}});
action(export, #{view := {record,N},model := #{history := H}} = S) ->
    case erm_gym_store:export(lists:nth(N,H)) of
        {ok,Dir} -> erm_gym_ui:notice(["CSV and Org saved in ",Dir]), S;
        {error,R} -> warn(R,S)
    end;
action(choose, S) -> draw(S#{view := choose});
action({cycle,C}, S) -> select({C,1},choose,S);
action({day,I}, #{model := #{selection := {C,_}}} = S) -> select({C,I},plan,S);
action({mode,Mode}, #{model := M} = S) -> draw(S#{model := M#{mode := Mode}});
action({rest,R}, S) -> draw(S#{rest := R});
action(start, #{program := P, model := M, coach := Name, rest := Rest} = S) ->
    case erm_gym_session:start(P,M,Name,Rest,erlang:system_time(second)) of
        {ok,Next} -> commit(Next,live,S);
        {error,R} -> warn(R,S)
    end;
action(review,S) -> navigate(review,S);
action(live,S) -> navigate(live,S);
action(discard,S) -> navigate(discard,S);
action(confirm_discard, #{view := discard,model := M} = S) ->
    commit(M#{active := undefined},plan,S);
action({finish,Mode}, #{view := review,model := M} = S) ->
    case erm_gym_session:finish(M,Mode,erlang:system_time(second)) of
        {ok,Finished} -> commit(Finished,{record,1},S#{page := 1});
        {error,R} -> warn(R,S)
    end;
action(Action, #{model := #{active := A}} = S) when is_map(A) ->
    case update(Action,S) of
        {ok,#{model := #{active := Next} = M}} ->
            View = case {Action,erm_gym_session:counts(Next)} of
                {Op,#{pending := 0}} when Op =:= log; Op =:= skip -> review;
                _ -> live
            end,
            commit(M,View,S);
        {error,R} -> warn(R,S)
    end;
action(_,S) -> S.

select(Key,V,#{model := M} = S) -> draw(S#{view := V, model := M#{selection := Key}}).
navigate(V, #{model := #{active := undefined}} = S) -> draw(S#{view := V});
navigate(V, #{model := M} = S) -> commit(M,V,S).

commit(Next,V,#{store := Store, model := M} = S) ->
    case erm_gym_store:save(Store,Next) of
        ok ->
            New = draw(S#{model := Next, view := V}),
            case running(M) =:= running(Next) of
                true -> New;
                false -> schedule(New)
            end;
        {error,R} -> warn(R,S)
    end.

running(#{active := #{paused := false}}) -> true;
running(_) -> false.

warn(Reason,S) -> erm_gym_ui:notice(error_message(Reason)), S.
error_message(appearance_unavailable) -> "Couldn’t open Theme & Appearance.";
error_message(plan_trainer_required) -> "Enter your trainer’s name before reviewing this plan.";
error_message(missing_cycle) -> "Give this cycle a name.";
error_message(duplicate_cycle) -> "There’s already a cycle with that name.";
error_message(last_cycle) -> "Create another cycle before removing this one.";
error_message(last_day) -> "Keep at least one day in each cycle.";
error_message(invalid_week) -> "Enter a week number from 1 to 999.";
error_message(invalid_day) -> "Enter a day number from 1 to 99.";
error_message(duplicate_day) -> "That slot is taken. Choose another day, variant or week.";
error_message(invalid_sets) -> "Enter 1 to 99 sets, or leave sets blank for an open movement.";
error_message(missing_movement) -> "Enter a movement name.";
error_message(empty_day) -> "This day is empty. Add a movement or remove the day before publishing.";
error_message(invalid_plan) -> "This plan couldn’t be validated. Check the days and movements.";
error_message(plan_limit) -> "The limit is 128 movements per day, 512 days per cycle and 256 cycles.";
error_message(trainer_required) -> "Enter the trainer’s name to start a supervised session.";
error_message(long_name) -> "Use a shorter trainer name.";
error_message(invalid_time) -> "Enter the time in seconds, for example 15s.";
error_message(invalid_reps) -> "Enter actual reps as a count, for example 8 or 8ea.";
error_message(invalid_rpe) -> "Enter an RPE from 1 to 10, such as 7.5, or leave it blank.";
error_message(too_long) -> "That entry is too long. Shorten it and try again.";
error_message(bad_draft) -> "Shorten your entry to save the draft.";
error_message(no_exact_value) -> "Enter actual values. Only single, unambiguous targets can fill empty fields.";
error_message(open_draft) -> "Log or clear the draft before completing this movement.";
error_message(draft_exists) -> "Clear the current draft before undoing the previous set.";
error_message(no_sets) -> "Log at least one set, or discard this session.";
error_message(gym_state_changed) -> "The log changed on disk. Reopen Gym to load that version.";
error_message(gym_write_failed) -> "Couldn’t save this change. Check disk space and folder permissions, then retry.";
error_message(gym_export_failed) -> "Couldn’t export. Check permissions on ~/Org/workouts.";
error_message(_) -> "This action is unavailable. Check your entries and try again.".

terminate(_, #{model := #{active := A},store := Store} = S) ->
    case A of
        undefined -> ok;
        _ ->
            Timed = tick(S),
            Last = try capture(Timed) of {ok,X} -> X; _ -> Timed catch _:_ -> Timed end,
            M = maps:get(model,Last),
            _ = erm_gym_store:save(Store,M#{active := (maps:get(active,M))#{paused := true}})
    end,
    erm_gym_ui:close().
format_status(Status) -> maps:without([state,message,log],Status).
