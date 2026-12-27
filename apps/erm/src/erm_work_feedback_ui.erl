%% Workbench alone owns the visible countdown. Background nodes and scans
%% cannot authorise a Codex turn. A ticket never survives the window.
-module(erm_work_feedback_ui).
-export([build/2,init/1,observe/2,advance/1,click/3,reset/1,tick/2,done/3,manual/2,pending/2]).

-define(DELAY,10000).
-define(STEP,200).

build(Header,Body) ->
    gtkgs:create(button,wb_feedback_toggle,Header,[{show,true},{label,"Auto-fix on"},
        {tooltip,"Toggle automatic Codex fixes for new verification failures in this window"}]),
    Bar = gtkgs:create(frame,wb_feedback_bar,Body,[{orient,horizontal},{spacing,12},
        {hexpand,true},{show,false},{class,"wb_card"}]),
    gtkgs:create(label,wb_feedback_status,Bar,[{wrap,true},{hexpand,true},{align,fill},
        {max_width_chars,94},{class,"wb_note"}]),
    gtkgs:create(button,wb_feedback_cancel,Bar,[{label,"Cancel send"},{show,false},
        {class,"wb_primary"},{accessible_label,"Cancel sending this failure to Codex"}]),
    ok.

init(S) ->
    Enabled = os:getenv("ERM_WORK_CODEX_AUTOFIX") =/= "0",
    toggle(Enabled,S#{feedback_jobs => #{}, feedback_queue => [], feedback => none}).

toggle(On,S) ->
    Stamp = make_ref(),
    Label = case On of true -> "Auto-fix on"; false -> "Auto-fix off" end,
    set(wb_feedback_toggle,[{data,Stamp},{label,Label}]),
    reset(S#{feedback_on => On,feedback_toggle => Stamp}).

reset(S) ->
    hide(S#{feedback_queue := [], feedback_since => erlang:system_time(nanosecond)}).

click(wb_feedback_toggle,Stamp,#{feedback_toggle := Stamp,feedback_on := On}=S) ->
    toggle(not On,S);
click(wb_feedback_cancel,Ref,#{feedback := #{ref := Ref,phase := countdown}}=S) ->
    notice("Cancelled. No failure report was sent.",hide(S));
click(_,_,S) -> S.

%% This input is emitted only for newly appended failed verification events.
%% Preserve event order. Each item gets its own full, visible countdown.
observe([],S) -> S;
observe(Items,#{feedback_on := true,watching := true,target := Repo,
                feedback_since := Since,feedback_queue := Q}=S) ->
    Fresh = [I || #{<<"repository">> := R,<<"updated">> := U}=I <- Items,
                  R =:= Repo, is_integer(U), U >= Since, not erm_work_pilot:managed(I), erm_work_feedback:eligible(I)],
    advance(S#{feedback_queue := lists:uniq(Q ++ Fresh)});
observe(_,S) -> S.

advance(#{feedback := none, feedback_queue := [I|Rest], job := idle, pending := false,
          confirm := none, conflict := none, merge_progress := none}=S) ->
    Next = S#{feedback_queue := Rest},
    case valid(I,S) of
        true ->
            Ref = make_ref(),
            Preparing = Next#{feedback := #{ref => Ref,phase => preparing,item => I}},
            worker({prepare,Ref,I},fun() -> erm_work_feedback:prepare(I) end,Preparing);
        false -> Next
    end;
advance(S) -> S.

pending(#{<<"id">> := Id},#{feedback := #{item := #{<<"id">> := Id}}}) -> true;
pending(_,_) -> false.

manual(#{<<"id">> := Id}=Item,#{feedback_queue := Q}=S) ->
    Next = S#{feedback_queue := [I || I <- Q, maps:get(<<"id">>,I) =/= Id]},
    case pending(Item,S) of true -> hide(Next); false -> Next end.

%% Monitor the workers, retaining no model prompt in the work ledger.
worker(Tag,Fun,#{feedback_jobs := Jobs}=S) ->
    {_,Mon} = spawn_monitor(fun() ->
        process_flag(sensitive,true),
        Result = try Fun() catch _:_ -> {error,<<"Check the session history.">>} end,
        exit({feedback_result,Result})
    end),
    S#{feedback_jobs := Jobs#{Mon => Tag}}.

done(Mon,Reason,#{feedback_jobs := Jobs}=S) ->
    {Tag,Rest} = maps:take(Mon,Jobs),
    Result = case Reason of
        {feedback_result,R} -> R;
        _ -> {error,<<"Feedback worker stopped. Check history.">>}
    end,
    finished(Tag,Result,S#{feedback_jobs := Rest}).

finished({prepare,Ref,I},Result,#{feedback := #{ref := Ref,phase := preparing}=F}=S) ->
    case {valid(I,S),Result} of
        {false,_} -> hide(S);
        {true,{ok,Ticket}} ->
            set(wb_feedback_cancel,[{data,Ref},{show,true}]),
            set(wb_feedback_bar,{show,true}),
            Context = case maps:get(hints,Ticket,[]) of
                [] -> [];
                Names -> ["    ·    ECAI  ",lists:join(", ",Names)]
            end,
            status(["Verification failed    ·    ",title(I),Context,"\n",
                    "Sending diagnostics to the original Codex thread for a fix. ERM will check the revision."]),
            set(wb_feedback_status,{tooltip,maps:get(prompt,Ticket,<<>>)}),
            update_retry(I,false,S),
            schedule(S#{feedback := F#{phase := countdown,ticket => Ticket,
                deadline => waiting, last => now_ms(), seconds => 10}});
        {true,{error,Why}} -> notice([title(I),"   ·   ",Why],hide(S))
    end;
finished({send,Ref,#{<<"repository">> := Repo}=I},Result,#{target := Repo,feedback := F}=S)
  when F =:= none; map_get(send_ref,F) =:= Ref ->
    Message = case Result of
        ok -> "Codex submitted a revision. Verification queued.";
        {error,Why} -> Why
    end,
    notice([title(I),"   ·   ",Message],S#{pending := true});
finished(_,_,S) -> S.

tick(Ref,#{feedback := #{ref := Ref,phase := notice}}=S) -> advance(hide(S));
tick(Ref,#{feedback := #{ref := Ref,phase := countdown,item := I,
                         last := Last,deadline := Deadline}=F}=S) ->
    Now = now_ms(),
    Visible = case gtkgs:read(wb_feedback_cancel,viewport) of
        #{mapped := true,fraction := Frac} when Frac >= 0.98 -> true;
        _ -> false
    end,
    case {valid(I,S),Visible,Deadline,Now-Last} of
        {false,_,_,_} -> notice("Auto-fix stopped. The work item or Workbench changed.",hide(S));
        {_,_,_,Gap} when Gap > 1200 -> notice("Auto-fix stopped after a display interruption.",hide(S));
        {true,false,waiting,_} -> schedule(S);
        {true,false,_,_} -> hide(S);
        {true,true,waiting,_} -> schedule(S#{feedback := F#{deadline := Now+?DELAY,last := Now}});
        {true,true,End,_} when Now >= End -> dispatch(I,maps:get(ticket,F),S);
        {true,true,End,_} ->
            Left = (End-Now+999) div 1000,
            schedule(S#{feedback := F#{last := Now, seconds := Left}})
    end;
tick(_,S) -> S.

schedule(#{feedback := #{ref := Ref,seconds := N}}=S) ->
    set(wb_feedback_cancel,{label,text(["Cancel send   ·   ",integer_to_list(N),"s"])}),
    erlang:send_after(?STEP,self(),{feedback_tick,Ref}),
    S.

dispatch(I,Ticket,S) ->
    Next = hide(S),
    Key = {maps:get(<<"repository">>,I),maps:get(<<"id">>,I),maps:get(<<"token">>,I)},
    Chat = maps:get(Key,maps:get(chats,S),undefined),
    Send = fun() ->
        case idle_chat(Chat) of
            true -> erm_work_feedback:send(Ticket);
            false -> {error,<<"Chat has pending edits or a running turn. Check it manually.">>}
        end
    end,
    Ref = make_ref(),
    Started = worker({send,Ref,I},Send,Next),
    #{feedback := F} = Requested = notice([title(I),"   ·   Requesting a fix in the original Codex thread…"],Started),
    Requested#{feedback := F#{send_ref => Ref}}.

idle_chat(undefined) -> true;
idle_chat(Pid) ->
    not is_process_alive(Pid) orelse gen_server:call(Pid,feedback_idle,1500) =:= true.

valid(#{<<"repository">> := Repo,<<"id">> := Id}=Item,
      #{target := Repo,job := idle,watching := true,feedback_on := true,
        confirm := none,conflict := none,merge_progress := none,repos := Repos,cards := Cards}=S) ->
    Same = case maps:find(Id,Cards) of
        error -> true; %% This failure may be outside the filtered list.
        {ok,#{item := Shown}} ->
            Keys = [<<"id">>,<<"token">>,<<"candidate">>,<<"patch">>,<<"updated">>,
                    <<"state">>,<<"main_head">>,<<"verification_order">>],
            maps:with(Keys,Shown) =:= maps:with(Keys,Item)
    end,
    Same andalso not manual_retry(Id,S) andalso
        lists:any(fun(R) -> maps:get(<<"path">>,R) =:= Repo andalso
                         maps:get(<<"available">>,R,false) =:= true end,Repos)
        andalso gtkgs:read(wb_repo,text) =:= Repo;
valid(_,_) -> false.

manual_retry(Id,#{workflow := #{gate := {#{<<"id">> := Id},_}}}) -> true;
manual_retry(_,_) -> false.

notice(Message,S) ->
    Ref = make_ref(),
    status(Message),
    set(wb_feedback_bar,{show,true}),
    erlang:send_after(3500,self(),{feedback_tick,Ref}),
    S#{feedback := #{phase => notice,ref => Ref}}.

hide(#{feedback := F}=S) ->
    set(wb_feedback_bar,{show,false}),
    set(wb_feedback_status,{tooltip,<<>>}),
    set(wb_feedback_cancel,{show,false}),
    case F of
        #{item := I} -> update_retry(I,true,S);
        _ -> ok
    end,
    S#{feedback := none}.

update_retry(I,Show,#{watching := Watching,workflow := #{item := I,gate := none}}) ->
    CanRetry = Show andalso Watching andalso erm_work_visual_model:retryable(I),
    set(wb_flow_retry,{show,CanRetry}),
    case CanRetry of
        true -> set(wb_flow_hint,{label,maps:get(<<"hint">>,I,<<>>)});
        false when not Show -> set(wb_flow_hint,{label,"Cancel the automatic request above to handle this failure manually."});
        false -> ok
    end;
update_retry(_,_,_) -> ok.

title(#{<<"id">> := Id,<<"title">> := T}) ->
    [erm_work_info:display(T,68),"  ·  ",string:slice(Id,0,8)].

now_ms() -> erlang:monotonic_time(millisecond).
text(X) -> unicode:characters_to_binary(X).
status(X) -> set(wb_feedback_status,{label,text(X)}).
set(N,Opts) -> ok = gtkgs:config(N,Opts).
