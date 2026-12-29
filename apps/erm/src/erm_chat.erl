%%% Native ERM conversation client for the authenticated ECAI API.
%%% The owner process alone touches GTK. HTTP runs in linked, monitored
%%% workers; a response is applied to its conversation, never the current tab.
-module(erm_chat).
-behaviour(gen_server).

-export([start/0, start/1, start_link/0, start_link/1, child_spec/1,
         show/0, hide/0, stop/0, status/0, new/0, open/1, send/1,
         new_window/0, open_in_new_window/0, status/1, stop/1, open/2, send/2,
         refresh/0, stop_waiting/0, configure/1, open_support/1, open_codex/2, open_codex/3, install_stylesheet/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3, format_status/1]).

-record(state, {config, api = erm_chat_api, window, widgets = #{}, gtk_monitor,
                instance, direct = false, support = undefined,
                chats = #{}, order = [], active, jobs = #{}, sidebar_epoch = 0,
                view_epoch = 0, personalities = [], projects = [],
                sidebar = true, connection = false, selectors = false,
                login = undefined, login_open = false,
                delete_confirm = undefined, notice = <<"Ready">>, visible = true}).

start() -> start(#{}).
start(#{new_window := true} = Options) -> start_instance(Options);
start(Options) when is_map(Options) ->
    case whereis(?MODULE) of
        P when is_pid(P) -> _ = show(), {ok, P};
        undefined -> start_instance(Options)
    end.

%% Only the primary window is registered. GTKGS widget names are owner-local.
start_instance(Options) ->
    case ensure_backend() of
        ok ->
            case whereis(erm_sup) of
                P when is_pid(P) -> supervisor:start_child(P, child_spec(Options));
                undefined when map_get(new_window, Options) =:= true ->
                    gen_server:start(?MODULE, Options, []);
                undefined -> gen_server:start({local, ?MODULE}, ?MODULE, Options, [])
            end;
        Error -> Error
    end.
start_link() -> start_link(#{}).
start_link(#{new_window := true} = Options) -> gen_server:start_link(?MODULE, Options, []);
start_link(Options) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Options, []).
child_spec(Options) ->
    Id = case Options of #{new_window := true} -> {?MODULE, make_ref()}; _ -> ?MODULE end,
    #{id => Id, start => {?MODULE, start_link, [Options]},
                        restart => temporary, shutdown => 5000, type => worker,
                        modules => [?MODULE]}.
show() -> case whereis(?MODULE) of undefined -> start(); _ -> call(show) end.
new_window() -> case whereis(?MODULE) of undefined -> start(); _ -> call(new_window) end.
open_in_new_window() -> call(open_in_new_window).
%% Reuse the signed-in connection like New window. No credential, primary
%% conversation ID, project, or chat history is returned to Workbench.
open_support(Owner) when is_pid(Owner) ->
    case whereis(?MODULE) of
        undefined -> support_window(Owner, #{});
        _ -> call({support, Owner})
    end.

support_window(Owner, Options) ->
    %% An installation can pin its Workbench knowledge indexes separately.
    Scoped = case application:get_env(erm, workbench_support_indexes) of
        undefined -> Options;
        {ok, Indexes} -> Options#{indexes => Indexes}
    end,
    start(Scoped#{new_window => true, support_owner => Owner,
                  direct => true, project_id => undefined}).

%% Codex threads have their own transport, lifecycle and GTK owner.
%% They never reuse an ECAI account token or submit to /ecai/conversations.
open_codex(Repo, Id) ->
    open_codex(Repo, Id, erm_codex_models:default()).

open_codex(Repo, Id, Choice) when is_binary(Repo), is_binary(Id) ->
    case ensure_backend() of
        ok ->
            case require_backend() of
                ok -> erm_chat_codex:start(Repo, Id, Choice);
                Error -> Error
            end;
        Error -> Error
    end.
hide() -> call(hide).
stop() -> case whereis(?MODULE) of undefined -> ok; _ -> gen_server:stop(?MODULE) end.
stop(Pid) when is_pid(Pid) -> gen_server:stop(Pid).
status() -> case whereis(?MODULE) of undefined -> not_started; _ -> call(status) end.
status(Pid) when is_pid(Pid) -> gen_server:call(Pid, status, 30000).
new() -> call(new).
open(Id) when is_binary(Id) -> call({open, Id}).
open(Pid, Id) when is_pid(Pid), is_binary(Id) -> gen_server:call(Pid, {open, Id}, 30000).
send(Text) -> call({send, Text}).
send(Pid, Text) when is_pid(Pid) -> gen_server:call(Pid, {send, Text}, 30000).
refresh() -> call(refresh).
stop_waiting() -> call(stop_waiting).
configure(Options) when is_map(Options) -> call({configure, Options}).
call(Request) ->
    case whereis(?MODULE) of
        undefined -> {error, not_started};
        _ -> gen_server:call(?MODULE, Request, 30000)
    end.

init(Options) ->
    process_flag(trap_exit, true),
    process_flag(sensitive, true),
    case prepare(Options) of
        {error, Reason} -> {stop, Reason};
        {ok, Config, Api} ->
            case require_backend() of
                ok ->
                    Instance = case Options of
                        #{new_window := true} ->
                            <<"erm_chat_", (integer_to_binary(erlang:unique_integer([positive])))/binary>>;
                        _ -> <<"erm_chat">>
                    end,
                    case install_stylesheet(Instance) of
                        ok -> init_ui(Config, Api, Options, Instance);
                        Error -> {stop, Error}
                    end;
                Error -> {stop, Error}
            end
    end.

init_ui(Config, Api, Options, Instance) ->
    try
        {Window, Widgets} = build_ui(Config, Options, Instance),
        Monitor = erlang:monitor(process, gtkgs:server()),
        Support = case Options of
            #{support_owner := Owner} when is_pid(Owner) ->
                #{owner => Owner, monitor => monitor(process, Owner)};
            _ -> undefined
        end,
        S0 = #state{config = Config, api = Api, window = Window, support = Support,
                    instance = Instance, direct = maps:get(direct, Options, maps:get(indexes, Config) =:= none),
                    widgets = Widgets, gtk_monitor = Monitor},
        S1 = new_chat(S0),
        self() ! {bootstrap, maps:get(initial_chat, Options, undefined)},
        {ok, S1}
    catch _:_ ->
        _ = safe(fun() -> gtkgs:remove_stylesheet(Instance) end),
        {stop, chat_ui_creation_failed}
    end.

start_window(open_in_new_window, #state{active = Id}) when not is_binary(Id) ->
    {error, unsaved_conversation};
start_window(Action, S) ->
    Id = case Action of new_window -> undefined; open_in_new_window -> S#state.active end,
    start((S#state.config)#{new_window => true, initial_chat => Id,
                           direct => S#state.direct, api_module => S#state.api}).

handle_call({support, Owner}, _, S) when is_pid(Owner) ->
    {reply, support_window(Owner, (S#state.config)#{api_module => S#state.api}), S};
handle_call({open, _}, _, #state{support = Support} = S) when is_map(Support) ->
    {reply, {error, support_window}, S};
handle_call(show, _From, S) ->
    ui(S#state.window, [{show, true}, {focus, true}]),
    S1 = S#state{visible = true},
    Next = case maps:get(token, S1#state.config, <<>>) of
        <<>> -> open_login(<<"Sign in to ECAI to load your conversations.">>, S1);
        _ -> S1
    end,
    {reply, ok, Next};
handle_call(hide, _From, S) ->
    ui(S#state.window, {show, false}),
    {reply, ok, close_login(S#state{visible = false})};
handle_call(status, _From, S) -> {reply, public_status(S), S};
handle_call(Action, _From, S) when Action =:= new_window; Action =:= open_in_new_window ->
    {reply, start_window(Action, S), S};
handle_call(new, _From, S) -> {reply, ok, new_chat(save_draft(S))};
handle_call({open, Id}, _From, S) -> {reply, ok, open_chat(Id, save_draft(S))};
handle_call({send, Text}, _From, S) ->
    {Reply, Next} = submit(Text, S), {reply, Reply, Next};
handle_call(refresh, _From, S) -> {reply, ok, refresh_all(S)};
handle_call(stop_waiting, _From, S) -> {reply, ok, stop_current(S)};
handle_call({configure, Options}, _From, S) ->
    case reconfigure(Options, S) of
        {ok, Next} -> {reply, ok, Next};
        {error, Error} -> {reply, {error, Error}, S}
    end;
handle_call(_, _, S) -> {reply, {error, unsupported_call}, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info({support_context, Owner, #{stage := Stage, next := Next, learning := Learning} = Context},
            #state{support = #{owner := Owner} = Support} = S) ->
    ui(w(stage, S), {text, Stage}),
    ui(w(next, S), {text, Next}),
    ui(w(learning, S), {text, <<"ECAI learning · "/utf8, Learning/binary>>}),
    Ready = S#state{support = Support#{context => Context}},
    update_send_control(Ready),
    {noreply, Ready};
handle_info({support_focus, Owner}, #state{support = #{owner := Owner}} = S) ->
    ui(S#state.window, [{show, true}, {focus, true}]),
    {noreply, S};
handle_info({'DOWN', Ref, process, _, _}, #state{support = #{monitor := Ref}} = S) ->
    {stop, normal, S};
handle_info({bootstrap, Id}, S) ->
    Ready = bootstrap(S),
    case is_binary(Id) andalso maps:get(token, S#state.config) =/= <<>> of
        true -> {noreply, open_chat(Id, discard_empty_drafts(Ready))};
        false -> {noreply, Ready}
    end;
handle_info({gtkgs, _, click, {action, Action}, _}, S) ->
    {noreply, action(Action, S)};
handle_info(workbench_unavailable, S) ->
    {noreply, notice(<<"Could not open Workbench. Check the ERM desktop installation.">>, S)};
handle_info({gtkgs, _, keypress, {action, submit}, ['Return', Text]}, S) ->
    {_, Next} = submit(Text, S), {noreply, Next};
handle_info({gtkgs, _, keypress, {action, search}, ['Return', Text]}, S) ->
    {noreply, search(Text, S)};
handle_info({gtkgs, _, keypress, {action, rename}, ['Return', Text]}, S) ->
    {noreply, update_current(#{<<"title">> => Text}, S)};
handle_info({gtkgs, _, keypress, {action, login_submit}, ['Return' | _]}, S) ->
    {noreply, start_login(S)};
handle_info({gtkgs, _, keypress, {action, shortcuts}, [Key, _]}, S) ->
    {noreply, shortcut(Key, S)};
handle_info({gtkgs, _, select, {action, personality}, [Index | _]}, S) ->
    {noreply, select_personality(Index, S)};
handle_info({gtkgs, _, select, {action, project}, [Index | _]}, S) ->
    {noreply, select_project(Index, S)};
handle_info({gtkgs, erm_chat_window, destroy, _, _}, S) ->
    %% GTKGS has already forgotten the destroyed subtree. Destroying the same
    %% logical ref during terminate would break the shared registry.
    {stop, normal, S#state{window = undefined}};
handle_info({gtkgs, erm_chat_window, hidden, _, _}, #state{instance = <<"erm_chat">>} = S) ->
    {noreply, close_login(S#state{visible = false})};
handle_info({gtkgs, erm_chat_window, hidden, _, _}, S) ->
    %% WM close hides the native window. An extra window has no tray restore.
    {stop, normal, S};
handle_info({gtkgs, erm_chat_login_window, hidden, _, _}, S) ->
    {noreply, close_login(S)};
handle_info({chat_result, Ref, Result}, S) ->
    case maps:take(Ref, S#state.jobs) of
        error -> {noreply, S};
        {Job, Rest} ->
            erlang:demonitor(maps:get(monitor, Job), [flush]),
            {noreply, result(Job, Result, S#state{jobs = Rest})}
    end;
handle_info({'DOWN', Monitor, process, _, _}, #state{gtk_monitor = Monitor} = S) ->
    {stop, normal, S};
handle_info({'DOWN', Monitor, process, _, _}, S) ->
    case [{Ref, J} || {Ref, J} <- maps:to_list(S#state.jobs),
                     maps:get(monitor, J) =:= Monitor] of
        [{Ref, Job}] ->
            Error = #{kind => worker_failed, message => <<"The request was interrupted.">>,
                      uncertain => is_write(maps:get(kind, Job))},
            {noreply, result(Job, {error, Error},
                            S#state{jobs = maps:remove(Ref, S#state.jobs)})};
        [] -> {noreply, S}
    end;
handle_info({'EXIT', _, _}, S) -> {noreply, S};
handle_info(_, S) -> {noreply, S}.

terminate(_, S) ->
    cancel_jobs(S),
    case S#state.login of
        undefined -> ok;
        LoginWindow -> _ = safe(fun() -> gtkgs:destroy(LoginWindow) end)
    end,
    case S#state.window of
        undefined -> ok;
        Window -> _ = safe(fun() -> gtkgs:destroy(Window) end)
    end,
    _ = safe(fun() -> gtkgs:remove_stylesheet(S#state.instance) end),
    ok.
code_change(_, S, _) -> {ok, S}.
format_status(Status) ->
    maps:map(fun(log, _) -> [];
                (_, _) -> redacted
             end, Status).

%% Each job carries its target, and each read carries a generation. No worker
%% can mutate widgets or relabel a reply as belonging to another conversation.
job(Kind, Context, Function, Arguments, S) ->
    Owner = self(), Ref = make_ref(), Api = S#state.api,
    Config = case Kind of
        send ->
            #{pending := #{indexes := Scope}} = maps:get(Context, S#state.chats),
            (S#state.config)#{indexes => Scope};
        _ -> S#state.config
    end,
    {Pid, Monitor} = spawn_opt(fun() ->
        process_flag(sensitive, true),
        Result = try apply(Api, Function, [Config | Arguments])
                 catch _:_ -> {error, #{kind => request_failed,
                     message => <<"The request could not be completed.">>,
                     uncertain => is_write(Kind)}} end,
        Owner ! {chat_result, Ref, Result}
    end, [link, monitor]),
    J = #{kind => Kind, context => Context, pid => Pid, monitor => Monitor},
    {Ref, S#state{jobs = maps:put(Ref, J, S#state.jobs)}}.

%% Opening help is local. No history listing or inference on startup.
bootstrap(#state{support = Support} = S) when is_map(Support) ->
    update_auth_control(S),
    notice(support_notice(S), S);
bootstrap(S) ->
    update_auth_control(S),
    case maps:get(token, S#state.config, <<>>) of
        <<>> ->
            open_login(<<"Sign in to ECAI to load your conversations.">>,
                       notice(<<"Sign in to use ECAI Chat.">>, S));
        _ ->
            S1 = refresh_sidebar(S),
            {_, S2} = job(personalities, none, personalities, [], S1),
            {_, S3} = job(projects, none, projects, [], S2),
            notice(<<"Connecting to ECAI…"/utf8>>, S3)
    end.

draft_meta(Title, #state{support = undefined}) ->
    #{<<"title">> => Title, <<"personality_ref">> => <<"default">>, <<"project_id">> => null};
draft_meta(_, _) ->
    #{<<"title">> => <<"Workbench support">>, <<"project_id">> => null,
      <<"personality_ref">> => application:get_env(erm, workbench_support_personality, <<"default">>)}.

new_chat(S) ->
    Id = {draft, make_ref()},
    Chat = #{conversation => draft_meta(<<"New chat">>, S),
             messages => [], draft => <<>>, pending => none, loaded => true},
    %% Empty, untouched welcome pages need not accumulate in the sidebar.
    S0 = discard_empty_drafts(S),
    S1 = S0#state{active = Id, chats = maps:put(Id, Chat, S0#state.chats),
                  order = [Id | S0#state.order], view_epoch = S0#state.view_epoch + 1,
                  delete_confirm = undefined},
    render_active(render_sidebar(S1)).

discard_empty_drafts(S) ->
    Keep = fun(Id, C) -> is_binary(Id) orelse maps:get(draft, C, <<>>) =/= <<>>
        orelse maps:get(pending, C, none) =/= none end,
    Chats = maps:filter(Keep, S#state.chats),
    S#state{chats = Chats, order = [I || I <- S#state.order, maps:is_key(I, Chats)]}.

open_chat(Id, S) ->
    C = maps:get(Id, S#state.chats, empty_chat(Id)),
    S0 = S#state{active = Id, chats = maps:put(Id, C, S#state.chats),
                 view_epoch = S#state.view_epoch + 1, delete_confirm = undefined},
    S1 = render_active(render_sidebar(S0)),
    case is_binary(Id) of true -> load_chat(Id, S1); false -> S1 end.

submit(Text0, S) ->
    case message(Text0) of
        {error, Reason} -> {{error, invalid_message}, notice(Reason, S)};
        {ok, Text} ->
            C = active_chat(S),
            case {maps:get(token, S#state.config, <<>>), maps:get(pending, C, none),
                  maps:get(loaded, C, true)} of
                {<<>>, _, _} ->
                    ui(w(composer, S), {text, Text}),
                    {{error, auth_required}, open_login(<<"Sign in before sending a message.">>,
                        notice(<<"Sign in to send messages.">>, save_draft(S)))};
                {_, none, true} ->
                    case mutation_busy(S#state.active, S) of
                        true -> {{error, conversation_busy}, notice(<<"Saving conversation settings…"/utf8>>, S)};
                        false -> submit_ready(Text, C, S)
                    end;
                {_, none, false} -> {{error, history_loading}, S};
                _ -> {{error, pending_request},
                      notice(<<"Check the outstanding reply before sending another message here.">>, S)}
            end
    end.

index_scope(#state{direct = true}) -> none;
index_scope(#state{config = #{indexes := none}}) -> all;
index_scope(S) -> maps:get(indexes, S#state.config).

submit_ready(Original, C, S) ->
    Text = case S#state.support of
        undefined -> Original;
        _ -> erm_work_support:encode(Original)
    end,
    case byte_size(Text) =< 16384 of
        true -> send_ready(Text, Original, C, S);
        false -> {{error, invalid_message},
                  notice(<<"Shorten the question to leave room for the Workbench guide.">>, S)}
    end.

%% Keep the exact submitted bytes for sequence reconciliation, but recover
%% only the editable user text if a send is rejected or interrupted.
send_ready(Text, Original, C, S) ->
    Id = S#state.active,
    Pending = #{text => Text, original => Original, baseline => max_seq(maps:get(messages, C, [])),
                state => waiting, indexes => index_scope(S)},
    C1 = C#{draft => <<>>, pending => Pending},
    S0 = put_chat(Id, C1, S),
    ui(w(composer, S), {text, <<>>}),
    case is_binary(Id) of
        true ->
            {Ref, S1} = job(send, Id, send, [Id, Text], S0),
            {{ok, Ref}, render_active(set_pending_ref(Id, Ref, S1))};
        false ->
            Meta = maps:get(conversation, C),
            Attrs0 = maps:with([<<"personality_ref">>, <<"project_id">>], Meta),
            Attrs = case maps:get(<<"title">>, Meta, <<"New chat">>) of
                <<"New chat">> -> Attrs0;
                Title -> Attrs0#{<<"title">> => Title}
            end,
            {Ref, S1} = job(create, Id, create, [Attrs], S0),
            {{ok, Ref}, render_active(set_pending_ref(Id, Ref, S1))}
    end.

set_pending_ref(Id, Ref, S) ->
    C = maps:get(Id, S#state.chats), P = maps:get(pending, C),
    put_chat(Id, C#{pending => P#{ref => Ref}}, S).

result(#{kind := login}, {ok, #{<<"access_token">> := Token}}, S) ->
    %% Re-authenticate under a new identity and discard the old account cache.
    case reconfigure(#{token => Token}, close_login(S)) of
        {ok, #state{support = Support} = Next} when is_map(Support) -> Next;
        {ok, Next} -> notice(<<"Signed in. Loading ECAI conversations…"/utf8>>, Next);
        {error, E} -> open_login(error_text(E), S)
    end;
result(#{kind := login}, {error, E}, S) ->
    login_error(E, S);
result(#{kind := login}, _, S) ->
    login_error(#{message => <<"The login response could not be verified.">>}, S);
result(_Job, {error, #{status := 401} = E}, S) ->
    unauthenticated(error_text(E), S);
result(_Job, {error, #{kind := unauthorized} = E}, S) ->
    unauthenticated(error_text(E), S);
result(#{kind := list, context := Epoch}, {ok, Payload},
       #state{sidebar_epoch = Epoch} = S) ->
    Conversations = valid_conversations(maps:get(<<"conversations">>, Payload, [])),
    render_sidebar(notice(<<"Connected to ECAI">>, merge_list(Conversations, S)));
result(#{kind := search, context := Epoch}, {ok, Payload},
       #state{sidebar_epoch = Epoch} = S) ->
    Rows = maps:get(<<"results">>, Payload, []),
    Conversations = valid_conversations([R#{<<"id">> => maps:get(<<"conversation_id">>, R)}
        || R <- Rows, is_map(R), is_binary(maps:get(<<"conversation_id">>, R, undefined))]),
    render_sidebar(merge_list(Conversations, S));
result(#{kind := Kind, context := Epoch}, {error, E}, #state{sidebar_epoch = Epoch} = S)
  when Kind =:= list; Kind =:= search -> notice(error_text(E), S);
result(#{kind := Kind}, _, S) when Kind =:= list; Kind =:= search -> S;
result(#{kind := personalities}, {ok, P}, S) ->
    Items = [I || I <- maps:get(<<"items">>, P, []), is_map(I),
                  is_binary(maps:get(<<"ref">>, I, undefined))],
    Names = [maps:get(<<"name">>, I, maps:get(<<"ref">>, I)) || I <- Items],
    ui(w(personalities, S), {items, Names}),
    Name = personality_name(maps:get(<<"personality_ref">>,
             maps:get(conversation, active_chat(S)), <<"default">>), Items),
    ui(w(personality, S), {label, <<Name/binary, "  ▾"/utf8>>}),
    S#state{personalities = Items};
result(#{kind := projects}, {ok, P}, S) ->
    Items = valid_conversations(maps:get(<<"projects">>, P, [])),
    ui(w(projects, S), {items, [<<"No project">> |
        [maps:get(<<"name">>, I, <<"Project">>) || I <- Items]]}),
    S#state{projects = Items};
result(#{kind := load, context := {Id, Epoch}}, {ok, P}, S0) ->
    S = preserve_draft(Id, S0),
    case maps:find(Id, S#state.chats) of
        error -> S;
        {ok, C} ->
            case maps:get(load_epoch, C, 0) =:= Epoch of
                false -> S;
                true ->
                    Messages = valid_messages(maps:get(<<"messages">>, P, [])),
                    Pending = reconcile_pending(maps:get(pending, C, none), Messages),
                    C1 = C#{conversation => maps:get(<<"conversation">>, P,
                                                     maps:get(conversation, C)),
                             messages => Messages, pending => Pending, loaded => true},
                    render_if_active(Id, put_chat(Id, reconcile_local(C1), S))
            end
    end;
result(#{kind := create, context := Old}, {ok, P}, S) ->
    case {maps:find(Old, S#state.chats), maps:get(<<"conversation">>, P, undefined)} of
        {{ok, C}, #{<<"id">> := Id} = Conversation} when is_binary(Id) ->
            Pending = maps:get(pending, C), Text = maps:get(text, Pending),
            C1 = C#{conversation => Conversation},
            Active = case S#state.active of Old -> Id; Other -> Other end,
            S0 = S#state{active = Active, sidebar_epoch = S#state.sidebar_epoch + 1,
                chats = maps:put(Id, C1, maps:remove(Old, S#state.chats)),
                order = unique([case I of Old -> Id; _ -> I end || I <- S#state.order])},
            {Ref, S1} = job(send, Id, send, [Id, Text], S0),
            render_if_active(Id, render_sidebar(set_pending_ref(Id, Ref, S1)));
        _ -> notice(<<"ECAI returned an invalid conversation. Refresh history before trying again.">>, S)
    end;
result(#{kind := send, context := Id}, {ok, P}, S) ->
    case maps:find(Id, S#state.chats) of
        {ok, C} ->
            case reply_messages(P, C) of
                {ok, C0, Added} ->
                    Ms = merge_messages(maps:get(messages, C, []), Added),
                    C1 = C0#{conversation => maps:get(<<"conversation">>, P,
                                                     maps:get(conversation, C)),
                             messages => Ms, pending => none, loaded => true,
                             load_epoch => maps:get(load_epoch, C, 0) + 1},
                    refresh_sidebar(render_if_active(Id, render_sidebar(put_chat(Id, C1,
                        S#state{sidebar_epoch = S#state.sidebar_epoch + 1}))));
                error -> request_error(send, Id, #{uncertain => true,
                    message => <<"Invalid reply. Check the saved conversation.">>}, S)
            end;
        error -> S
    end;
result(#{kind := update, context := Id}, {ok, P}, S0) ->
    S = preserve_draft(Id, S0#state{sidebar_epoch = S0#state.sidebar_epoch + 1}),
    case maps:find(Id, S#state.chats) of
        {ok, C} -> refresh_sidebar(render_if_active(Id, render_sidebar(put_chat(Id,
            C#{conversation => maps:get(<<"conversation">>, P, maps:get(conversation, C)),
               load_epoch => maps:get(load_epoch, C, 0) + 1}, S))));
        error -> S
    end;
result(#{kind := delete, context := Id}, {ok, _}, S) ->
    S0 = S#state{chats = maps:remove(Id, S#state.chats), sidebar_epoch = S#state.sidebar_epoch + 1,
                  order = lists:delete(Id, S#state.order), delete_confirm = undefined},
    refresh_sidebar(case S#state.active =:= Id of true -> new_chat(S0); false -> render_sidebar(S0) end);
result(#{kind := Kind, context := Context}, {error, Error}, S) ->
    request_error(Kind, Context, Error, S);
result(_, _, S) -> notice(<<"Unexpected ECAI response. Refresh to check saved history.">>, S).

%% Never manufacture a sequence number for an answer the service could not
%% save. Keep it in this window, attached to the durable question across GETs.
reply_messages(#{<<"history_saved">> := false, <<"user_message">> := #{<<"id">> := Key} = U,
                 <<"reply">> := Text} = P, C) when is_binary(Text) ->
    Local = maps:get(local_replies, C, #{}),
    Meta = case maps:get(<<"retrieval">>, P, undefined) of
        #{<<"selection">> := Sel} = R ->
            (maps:with([<<"learning">>, <<"fallback">>], R))#{<<"retrieval_selection">> => Sel};
        _ -> #{}
    end,
    A = #{<<"role">> => <<"assistant">>, <<"content">> => Text,
          <<"meta">> => Meta, local_only => true},
    case {string:trim(Text), valid_messages([U])} of
        {<<>>, _} -> error;
        {_, [U]} -> {ok, C#{local_replies => Local#{Key => A}}, [U]};
        _ -> error
    end;
reply_messages(#{<<"user_message">> := U, <<"assistant_message">> :=
                 #{<<"content">> := Text} = A}, C) when is_map(U), is_binary(Text) ->
    case {string:trim(Text), valid_messages([U, A])} of
        {<<>>, _} -> error;
        {_, [U, A]} -> {ok, C, [U, A]};
        _ -> error
    end;
reply_messages(_, _) -> error.

%% A timed-out append may finish after the reply was delivered. Only remove
%% the warning when the same question and answer are visible together.
reconcile_local(#{local_replies := Local, messages := Messages} = C) ->
    case drop_saved(Messages, Local) of
        Left when map_size(Left) =:= 0 -> maps:remove(local_replies, C);
        Left -> C#{local_replies => Left}
    end;
reconcile_local(C) -> C.

drop_saved([#{<<"role">> := <<"user">>, <<"id">> := Id, <<"seq">> := U},
            #{<<"role">> := <<"assistant">>, <<"content">> := Text, <<"seq">> := A} | Rest], Local)
  when A =:= U + 1 ->
    case maps:find(Id, Local) of
        {ok, #{<<"content">> := Text}} -> drop_saved(Rest, maps:remove(Id, Local));
        _ -> drop_saved(Rest, Local)
    end;
drop_saved([_ | Rest], Local) -> drop_saved(Rest, Local);
drop_saved([], Local) -> Local.

request_error(create, Id, E, S) ->
    %% No message is sent until root receives a successful create result.
    %% A lost create reply may leave an empty server conversation, but the
    %% submitted text remains safely unsent and recoverable as a local draft.
    case maps:find(Id, S#state.chats) of
        {ok, #{pending := P} = C} when is_map(P) ->
            S1 = render_if_active(Id, put_chat(Id,
                C#{pending => none, draft => maps:get(original, P)}, S)),
            notice(error_text(E), refresh_sidebar(S1));
        _ -> S
    end;
request_error(send, Id, E, S) ->
    case maps:find(Id, S#state.chats) of
        {ok, C} ->
            P = maps:get(pending, C, none),
            case is_map(P) of
                false -> S;
                true ->
                    Uncertain = maps:get(uncertain, E, true),
                    C1 = case Uncertain of
                        true -> C#{pending => maps:remove(ref, P#{state => uncertain, error => error_text(E)})};
                        false -> C#{pending => none, draft => maps:get(original, P)}
                    end,
                    S1 = render_if_active(Id, put_chat(Id, C1, S)),
                    S2 = notice(error_text(E), S1),
                    case Uncertain andalso is_binary(Id) of
                        true -> load_chat(Id, S2);
                        false -> S2
                    end
            end;
        error -> S
    end;
request_error(Kind, Id, E, S0) when Kind =:= update; Kind =:= delete ->
    S = preserve_draft(Id, S0),
    case maps:get(uncertain, E, false) of
        true ->
            C = maps:get(Id, S#state.chats),
            S1 = render_if_active(Id, put_chat(Id, C#{loaded => false}, S)),
            notice(error_text(E), load_chat(Id, refresh_sidebar(S1)));
        false -> notice(error_text(E), render_if_active(Id, S))
    end;
request_error(load, {Id, Epoch}, #{status := 404} = E, S) ->
    case maps:find(Id, S#state.chats) of
        {ok, #{load_epoch := Epoch}} ->
            S0 = preserve_draft(Id, S), C = maps:get(Id, S0#state.chats),
            Draft = case maps:get(pending, C, none) of
                #{original := Text} -> Text;
                _ -> maps:get(draft, C, <<>>)
            end,
            LocalId = {draft, make_ref()},
            Meta = draft_meta(<<"Recovered draft">>, S0),
            Recovered = #{conversation => Meta, messages => [], draft => Draft,
                          pending => none, loaded => true},
            Active = case S0#state.active of Id -> LocalId; Other -> Other end,
            Chats = maps:put(LocalId, Recovered, maps:remove(Id, S0#state.chats)),
            S1 = S0#state{active = Active, chats = Chats,
                order = unique([LocalId | lists:delete(Id, S0#state.order)])},
            S2 = render_if_active(LocalId, render_sidebar(S1)),
            notice(<<(error_text(E))/binary, " Your unsent text has been kept as a local draft.">>, S2);
        _ -> S
    end;
request_error(_, _, E, S) -> notice(error_text(E), S).

reconcile_pending(none, _) -> none;
reconcile_pending(#{state := waiting} = P, _) -> P;
reconcile_pending(P, Messages) ->
    Base = maps:get(baseline, P), Text = maps:get(text, P),
    Tail = [M || M <- Messages, maps:get(<<"seq">>, M, 0) > Base],
    %% The API has no request IDs. If another client interleaved a turn, do
    %% not claim that its assistant message resolves our unknown request.
    case Tail of
        [#{<<"role">> := <<"user">>, <<"content">> := Text, <<"seq">> := U},
         #{<<"role">> := <<"assistant">>, <<"seq">> := A, <<"content">> := Answer}] ->
            case U =:= Base + 1 andalso A =:= Base + 2 andalso string:trim(Answer) =/= <<>> of
                true -> none;
                false -> P
            end;
        _ -> P
    end.

stop_current(S) ->
    Id = S#state.active, C = active_chat(S),
    case maps:get(pending, C, none) of
        #{ref := Ref} = P ->
            Kind = case maps:find(Ref, S#state.jobs) of
                {ok, J} -> maps:get(kind, J);
                error -> send
            end,
            S0 = cancel_job(Ref, S),
            C1 = case Kind of
                create -> C#{pending => none, draft => maps:get(original, P)};
                _ -> C#{pending => maps:remove(ref, P#{state => uncertain})}
            end,
            S1 = render_active(put_chat(Id, C1, S0)),
            Text = case Kind of
                create -> <<"Stopped creating the chat. Your message is still an unsent draft.">>;
                _ -> <<"Stopped waiting. ECAI may still finish; use Check reply to reload history.">>
            end,
            S2 = notice(Text, S1),
            case is_binary(Id) of true -> load_chat(Id, S2); false -> refresh_sidebar(S2) end;
        _ -> S
    end.

load_chat(Id, S) ->
    C = maps:get(Id, S#state.chats, empty_chat(Id)),
    Epoch = maps:get(load_epoch, C, 0) + 1,
    {_, S1} = job(load, {Id, Epoch}, get, [Id],
                   put_chat(Id, C#{load_epoch => Epoch}, S)), S1.
refresh_all(S) ->
    S1 = refresh_sidebar(S),
    case S#state.active of Id when is_binary(Id) -> load_chat(Id, S1); _ -> S1 end.
refresh_sidebar(#state{support = Support} = S) when is_map(Support) -> S;
refresh_sidebar(S) ->
    Epoch = S#state.sidebar_epoch + 1,
    {_, S1} = job(list, Epoch, list, [], S#state{sidebar_epoch = Epoch}), S1.
search(Text, S) ->
    case string:trim(to_binary(Text)) of
        <<>> -> refresh_sidebar(S);
        Query ->
            Epoch = S#state.sidebar_epoch + 1,
            {_, S1} = job(search, Epoch, search, [Query], S#state{sidebar_epoch = Epoch}), S1
    end.

action(workbench, S) ->
    Owner = self(),
    spawn(fun() ->
        try erm_workbench:show() of
            {ok, _} -> ok;
            ok -> ok;
            _ -> Owner ! workbench_unavailable
        catch
            _:_ -> Owner ! workbench_unavailable
        end
    end),
    S;
action(new, #state{support = Support} = S) when is_map(Support) ->
    case maps:get(pending, active_chat(S), none) of
        none ->
            %% No sidebar here. Preserve unsent text and release the old cache.
            Draft = read_text(w(composer, S)),
            restore_question(Draft, new_chat(S#state{chats = #{}, order = []}));
        _ -> notice(<<"Resolve the outstanding reply first.">>, S)
    end;
action(add_status, #state{support = #{context := Context}} = S) ->
    append_question(erm_work_support:summary(Context), S);
action({support_question, Question}, #state{support = Support} = S) when is_map(Support) ->
    append_question(Question, S);
action(new, S) -> new_chat(save_draft(S));
action(Action, S) when Action =:= new_window; Action =:= open_in_new_window ->
    case start_window(Action, S) of
        {ok, _} -> S;
        {error, unsaved_conversation} -> notice(<<"Send a message to save this conversation first.">>, S);
        _ -> notice(<<"Unable to open another chat window.">>, S)
    end;
action({direct, false}, #state{support = Support, config = #{indexes := none}} = S)
  when is_map(Support) ->
    notice(<<"Knowledge lookup is disabled for support.">>, S);
action({direct, Direct}, S) ->
    Next = S#state{direct = Direct},
    update_mode(Next),
    notice(case {Direct, maps:get(pending, active_chat(S), none)} of
        {true, #{state := uncertain}} ->
            <<"Direct selected. Check reply or use Try in new chat to review the prompt before resending.">>;
        {true, _} -> <<"Direct sends new messages and conversation history to the model without index lookup.">>;
        {false, _} when is_map(S#state.support) ->
            <<"Indexed can use your permitted knowledge indexes and related account history.">>;
        {false, _} -> <<"New messages will use your configured knowledge indexes.">>
    end, Next);
action({open, Id}, S) -> open_chat(Id, save_draft(S));
action({earlier, Id}, #state{active = Id} = S0) ->
    S = save_draft(S0), C = active_chat(S),
    Count = maps:get(display_count, C, 100) + 100,
    render_active(put_chat(Id, C#{display_count => Count}, S), top);
action(submit, S) -> {_, S1} = submit(read_text(w(composer, S)), S), S1;
action(stop_waiting, S) -> stop_current(S);
action(recover_draft, S) ->
    case maps:get(pending, active_chat(S), none) of
        #{original := Text} ->
            Base = case S#state.support of
                undefined -> S;
                _ -> S#state{chats = #{}, order = []}
            end,
            S1 = new_chat(Base),
            ui(w(composer, S1), [{text, Text}, {focus, true}]),
            notice(<<"Prompt copied into a new, unsent chat. Review it before sending.">>, save_draft(S1));
        _ -> S
    end;
action(refresh, S) ->
    case maps:get(token, S#state.config, <<>>) of
        <<>> -> open_login(<<"Sign in to refresh conversations.">>, S);
        _ -> refresh_all(S)
    end;
action(sidebar, S) ->
    Show = not S#state.sidebar, ui(w(sidebar, S), {show, Show}), S#state{sidebar = Show};
action(auth_button, S) ->
    case maps:get(token, S#state.config, <<>>) of
        <<>> -> open_login(<<"Sign in to ECAI.">>, S);
        _ -> unauthenticated(<<"Disconnected locally. Your server token has not been revoked.">>, S)
    end;
action(login_submit, S) -> start_login(S);
action(login_cancel, S) -> close_login(S);
action(login_bearer, S) ->
    S1 = close_login(S),
    ui(w(connection, S1), {show, true}),
    S1#state{connection = true};
action(connection, S) ->
    Show = not S#state.connection, ui(w(connection, S), {show, Show}),
    S#state{connection = Show};
action(selectors, S) ->
    Show = not S#state.selectors, ui(w(selectors, S), {show, Show}),
    S#state{selectors = Show};
action(connect, S) ->
    Token = read_text(w(token, S)), URL = read_text(w(endpoint, S)),
    ui(w(token, S), {text, <<>>}),
    %% An empty field preserves the existing token; it is never prefilled.
    Options = case Token of <<>> -> #{base_url => URL}; _ -> #{base_url => URL, token => Token} end,
    case reconfigure(Options, S) of
        {ok, Next} -> Next;
        {error, Error} -> notice(error_text(Error), S)
    end;
action(pin, S) ->
    C = maps:get(conversation, active_chat(S)),
    update_current(#{<<"pinned">> => not maps:get(<<"pinned">>, C, false)}, S);
action(delete, S) -> delete_current(S);
action({copy, Text}, S) ->
    ui(S#state.window, {clipboard_text, Text}), notice(<<"Copied to clipboard">>, S);
action({review, _}, #state{support = Support} = S) when is_map(Support) -> S;
action({review, Spec}, S) ->
    case erm_chat_terminal:review(Spec) of
        ok -> notice(<<"Review the command in the new terminal. Type RUN there only if you trust it.">>, S);
        {error, Reason} -> notice(Reason, S)
    end;
action({prompt, Text}, S) ->
    ui(w(composer, S), [{text, Text}, {focus, true}]), save_draft(S);
action(_, S) -> S.

append_question(Text, S) ->
    case maps:get(pending, active_chat(S), none) of
        none ->
            Draft = read_text(w(composer, S)),
            Next = case {string:trim(Draft), binary:match(Draft, Text)} of
                {<<>>, _} -> Text;
                {_, nomatch} -> <<Draft/binary, "\n\n", Text/binary>>;
                _ -> Draft
            end,
            notice(<<"Review this draft before sending. ECAI saves sent messages.">>,
                   restore_question(Next, S));
        _ -> S
    end.

restore_question(Draft, S) ->
    ui(w(composer, S), [{text, Draft}, {focus, true}]),
    save_draft(S).

shortcut(new_chat, S) -> action(new, S);
shortcut(focus_composer, S) -> ui(w(composer, S), {focus, true}), S;
shortcut(escape, S) ->
    case S#state.login_open of
        true -> close_login(S);
        false -> shortcut_escape(S)
    end;
shortcut(_, S) -> S.
shortcut_escape(S) ->
    case maps:get(pending, active_chat(S), none) of
        #{state := waiting} -> stop_current(S);
        _ ->
            ui(w(connection, S), {show, false}),
            case S#state.support of undefined -> ui(w(selectors, S), {show, false}); _ -> ok end,
            S#state{connection = false, selectors = false, delete_confirm = undefined}
    end.

delete_current(S) ->
    Id = S#state.active, C = active_chat(S),
    case {maps:get(pending, C, none), S#state.delete_confirm, mutation_busy(Id, S)} of
        {none, Id, false} when is_binary(Id) ->
            S0 = save_draft(S),
            {_, S1} = job(delete, Id, delete, [Id], S0),
            update_send_control(S1),
            notice(<<"Deleting conversation…"/utf8>>, S1#state{delete_confirm = undefined});
        {none, Id, false} ->
            new_chat(S#state{chats = maps:remove(Id, S#state.chats),
                            order = lists:delete(Id, S#state.order)});
        {none, _, false} ->
            notice(<<"Delete this conversation? Click Delete again to confirm.">>,
                   S#state{delete_confirm = Id});
        _ -> notice(<<"Check the outstanding reply before deleting this conversation.">>, S)
    end.

update_current(Patch, S) ->
    Id = S#state.active, C = active_chat(S),
    case {maps:get(pending, C, none), mutation_busy(Id, S)} of
        {none, false} ->
            S0 = save_draft(S),
            case is_binary(Id) of
                true ->
                    {_, S1} = job(update, Id, update, [Id, Patch], S0),
                    update_send_control(S1), notice(<<"Saving conversation settings…"/utf8>>, S1);
                false -> render_active(render_sidebar(put_chat(Id,
                    (active_chat(S0))#{conversation => maps:merge(maps:get(conversation, C), Patch)}, S0)))
            end;
        _ -> notice(<<"Wait for the current reply before changing this conversation.">>, S)
    end.
select_personality(Index, S) when is_integer(Index), Index >= 0 ->
    case nth0(Index, S#state.personalities) of
        #{<<"ref">> := Ref} -> update_current(#{<<"personality_ref">> => Ref}, S);
        _ -> S
    end;
select_personality(_, S) -> S.
select_project(0, S) -> update_current(#{<<"project_id">> => null}, S);
select_project(Index, S) when is_integer(Index), Index > 0 ->
    case nth0(Index - 1, S#state.projects) of
        #{<<"id">> := Id} -> update_current(#{<<"project_id">> => Id}, S);
        _ -> S
    end;
select_project(_, S) -> S.

reconfigure(Options, S) ->
    case maps:size(S#state.jobs) > 0 of
        true -> {error, #{message => <<"Finish or resolve outstanding requests before changing the connection.">>}};
        false ->
            Config0 = case Options of
                #{timeout_ms := Limit} when not is_map_key(reply_timeout_ms, Options) ->
                    (S#state.config)#{reply_timeout_ms => Limit};
                _ -> S#state.config
            end,
            case erm_chat_api:config(maps:merge(Config0, Options)) of
                {error, E} -> {error, E};
                {ok, Config} ->
                    case origin(Config) =/= origin(S#state.config)
                         andalso not maps:is_key(token, Options) of
                        true -> {error, #{message => <<"Enter a token for the new server. Existing credentials are not reused across servers.">>}};
                        false ->
                    %% Account/endpoint changes cannot display another account's cache.
                    ui(w(connection, S), {show, false}),
                    ui(w(endpoint, S), {text, maps:get(base_url, Config)}),
                    Direct = case maps:is_key(indexes, Options) of
                        true -> maps:get(indexes, Config) =:= none;
                        false -> S#state.direct
                    end,
                    %% Preserve an unsigned support draft through interactive sign-in.
                    Draft = case {S#state.support, maps:get(token, S#state.config)} of
                        {Support, <<>>} when is_map(Support) -> read_text(w(composer, S));
                        _ -> <<>>
                    end,
                    S0 = new_chat(close_login(S#state{config = Config, direct = Direct, chats = #{}, order = [],
                         personalities = [], projects = [], connection = false,
                         sidebar_epoch = S#state.sidebar_epoch + 1})),
                    Ready = bootstrap(S0),
                    {ok, case Draft of <<>> -> Ready; _ -> restore_question(Draft, Ready) end}
                    end
            end
    end.

%% Login uses a separate GTK application-modal transient window, not a webview.
%% The password and bearer never appear in status, labels, or persistent files.
open_login(Message, #state{login = undefined} = S0) ->
    try
        LoginWindow = create(window, erm_chat_login_window, gtkgs:server(),
            [{title, <<"Sign in to ECAI">>}, {width, 480}, {height, 490},
             {min_width, 400}, {class, "erm-chat-login"},
             {window_role, "chat-login"}, {modal, true},
             {transient_for_class, S0#state.instance}]),
        Box = frame(LoginWindow, vertical, "chat-login-panel", [{spacing, 12}]),
        _ = label(Box, <<"Sign in to ECAI">>, "chat-login-title", []),
        _ = label(Box, <<"Your account credentials stay in memory and are sent to the configured ECAI server.">>,
                  "chat-muted", [{wrap, true}]),
        _ = label(Box, <<"ECAI server">>, "chat-muted", []),
        Endpoint = create(entry, erm_chat_login_endpoint, Box,
            [{text, maps:get(base_url, S0#state.config)}, {hexpand, true}]),
        _ = label(Box, <<"Email">>, "chat-muted", []),
        Email = create(entry, erm_chat_login_email, Box,
            [{placeholder, "Account email"}, {hexpand, true}]),
        _ = label(Box, <<"Password">>, "chat-muted", []),
        Password = create(entry, erm_chat_login_password, Box,
            [{placeholder, "Account password"}, {secret, true}, {hexpand, true},
             {data, {action, login_submit}}]),
        Status = label(Box, Message, "chat-login-status", [{wrap, true}]),
        Buttons = frame(Box, horizontal, "chat-login-buttons", [{spacing, 8}]),
        _ = button(Buttons, <<"Use bearer token">>, login_bearer, "chat-quiet"),
        _ = button(Buttons, <<"Cancel">>, login_cancel, "chat-quiet"),
        Submit = button(Buttons, <<"Sign in">>, login_submit, "chat-primary"),
        S1 = S0#state{login = LoginWindow,
           widgets = maps:merge(S0#state.widgets, #{login_window => LoginWindow,
             login_endpoint => Endpoint, login_email => Email,
             login_password => Password, login_status => Status,
             login_submit => Submit})},
        open_login(Message, S1)
    catch _:_ -> notice(<<"Could not display the ECAI sign-in window.">>, S0)
    end;
open_login(Message, #state{login = LoginWindow} = S) ->
    ui(w(login_status, S), {text, Message}),
    ui(w(login_endpoint, S), {text, maps:get(base_url, S#state.config)}),
    ui(LoginWindow, [{show, true}, {focus, true}]),
    case login_busy(S) of
        true -> ok;
        false -> ui(w(login_email, S), {focus, true})
    end,
    S#state{login_open = true}.

close_login(#state{login = undefined} = S) -> S;
close_login(S) ->
    S1 = cancel_login(S),
    ui(w(login_submit, S1), {enable, true}),
    ui(w(login_password, S1), {text, <<>>}),
    ui(w(login_window, S1), {show, false}),
    S1#state{login_open = false}.

cancel_login(S) ->
    LoginJobs = maps:filter(fun(_, J) -> maps:get(kind, J) =:= login end,
                            S#state.jobs),
    Rest = maps:without(maps:keys(LoginJobs), S#state.jobs),
    maps:foreach(fun(_, J) ->
        exit(maps:get(pid, J), kill),
        erlang:demonitor(maps:get(monitor, J), [flush])
    end, LoginJobs),
    S#state{jobs = Rest}.

login_busy(S) ->
    lists:any(fun(J) -> maps:get(kind, J) =:= login end, maps:values(S#state.jobs)).

start_login(#state{login_open = false} = S) -> S;
start_login(S) ->
    case login_busy(S) of
        true -> S;
        false ->
            Email = read_text(w(login_email, S)),
            Password = read_text(w(login_password, S)),
            Url = read_text(w(login_endpoint, S)),
            ui(w(login_password, S), {text, <<>>}),
            Candidate = maps:merge(S#state.config, #{base_url => Url, token => <<>>}),
            case erm_chat_api:config(Candidate) of
                {error, E} -> login_error(E, S);
                {ok, AuthConfig} ->
                    case {byte_size(Email) > 0, byte_size(Password) > 0} of
                        {true, true} ->
                            %% No session or conversation request runs until login completes.
                            {_, S1} = job(login, none, login, [Email, Password],
                                          S#state{config = AuthConfig}),
                            ui(w(login_submit, S1), {enable, false}),
                            ui(w(login_status, S1), {text, <<"Signing in…"/utf8>>}),
                            S1;
                        _ -> login_error(#{message => <<"Enter your email address and password.">>}, S)
                    end
            end
    end.

login_error(E, S) ->
    ui(w(login_submit, S), {enable, true}),
    ui(w(login_password, S), {text, <<>>}),
    Message = case maps:get(status, E, undefined) of
        404 -> <<"Account login is not available at this server URL. Check the ECAI gateway address or use a bearer token.">>;
        _ -> error_text(E)
    end,
    open_login(Message, S).

unauthenticated(Message, S0) ->
    %% Revoke local access immediately. Never retain the previous account's
    %% messages across a failed token validation or account switch.
    Draft = case maps:get(S0#state.active, S0#state.chats, undefined) of
        #{pending := #{original := PendingText}} -> PendingText;
        #{draft := Existing} -> Existing;
        _ -> <<>>
    end,
    cancel_jobs(S0),
    Config = (S0#state.config)#{token => <<>>},
    S1 = new_chat(S0#state{jobs = #{}, config = Config,
            chats = #{}, order = [], projects = [], personalities = [],
            sidebar_epoch = S0#state.sidebar_epoch + 1}),
    ui(w(composer, S1), {text, Draft}),
    update_auth_control(S1),
    open_login(Message, notice(<<"ECAI authentication required.">>, save_draft(S1))).

update_auth_control(S) ->
    Label = case maps:get(token, S#state.config, <<>>) of
        <<>> -> <<"Sign in">>; _ -> <<"Disconnect">>
    end,
    ui(w(auth_button, S), {label, Label}).

%% Native layout. All dynamic server IDs remain data, never atoms.
build_ui(Config, Options, Instance) ->
    IsSupport = is_pid(maps:get(support_owner, Options, undefined)),
    {Caption, Width, Height, Min, Class} = case IsSupport of
        true -> {<<"ECAI · Workbench support"/utf8>>, 660, 750, 500, <<"erm-chat support ">>};
        false -> {<<"ECAI · ERM Chat"/utf8>>, 1180, 820, 640, <<"erm-chat ">>}
    end,
    Window = create(window, erm_chat_window, gtkgs:server(),
        [{title, Caption}, {width, maps:get(width, Options, Width)},
         {height, maps:get(height, Options, Height)}, {min_width, Min}, {min_height, 480}, {wm_class, "erm_chat"},
         {wm_instance, "erm_chat"}, {window_role, "chat"}, {class, <<Class/binary, Instance/binary>>},
         {chat_shortcuts, true}, {data, {action, shortcuts}}]),
    Root = frame(Window, horizontal, "chat-root", [{expand, true}]),
    {Main, HeaderWidgets} = case IsSupport of
        true -> support_header(Root, Config);
        false -> chat_header(Root, Config)
    end,
    Connection = frame(Main, vertical, "chat-panel", [{spacing, 8}, {show, false}]),
    _ = label(Connection, <<"Connect to ECAI">>, "chat-panel-title", []),
    _ = label(Connection, <<"Server URL">>, "chat-muted", []),
    Endpoint = create(entry, erm_chat_endpoint, Connection,
        [{text, maps:get(base_url, Config)}, {hexpand, true}]),
    _ = label(Connection, <<"API token">>, "chat-muted", []),
    Token = create(entry, erm_chat_token, Connection, [{secret, true},
        {placeholder, "Bearer token — held in memory for this session"}, {hexpand, true}]),
    _ = button(Connection, <<"Connect">>, connect, "chat-primary"),
    SelectorWidgets = case IsSupport of true -> #{}; false -> chat_selectors(Main) end,
    Transcript = create(scrolled, erm_chat_transcript, Main,
        [{expand, true}, {hscroll, never}, {vscroll, automatic}, {follow_bottom, true},
         {class, "chat-transcript"}]),
    ComposerWrap = frame(Main, vertical, "chat-composer-wrap", [{hexpand, true}]),
    ComposerCard = frame(ComposerWrap, vertical, "chat-composer-card", [{hexpand, true}]),
    EditorHeight = case IsSupport of true -> 82; false -> 100 end,
    EditorScroll = create(scrolled, erm_chat_editor_scroll, ComposerCard,
        [{height, EditorHeight}, {hscroll, never}, {vscroll, automatic}, {hexpand, true}]),
    Composer = create(editor, erm_chat_composer, EditorScroll,
        [{wrap, true}, {editable, true}, {submit_on_enter, true}, {hexpand, true},
         {class, "chat-composer"}, {data, {action, submit}}]),
    Controls = frame(ComposerCard, horizontal, "chat-composer-controls", [{spacing, 10}]),
    Modes = frame(Controls, horizontal, "chat-modes", [{spacing, 2}]),
    Indexed = button(Modes, <<"Indexed">>, {direct, false}, "chat-mode"),
    Direct = button(Modes, <<"Direct">>, {direct, true}, "chat-mode"),
    ui(Indexed, {tooltip, "Use permitted indexes and, by default, ECAI learning"}),
    ui(Direct, {tooltip, "Chat with the model directly, without a knowledge index"}),
    _ = label(Controls, <<"Enter to send · Shift+Enter for a new line"/utf8>>,
              "chat-hint", [{hexpand, true}, {wrap, true}]),
    Check = button(Controls, <<"Check reply">>, refresh, "chat-quiet"),
    Recover = button(Controls, <<"Try in new chat">>, recover_draft, "chat-quiet"),
    Stop = button(Controls, <<"Stop waiting">>, stop_waiting, "chat-quiet"),
    Send = button(Controls, <<"Send  ↑"/utf8>>, submit, "chat-send"),
    Status = label(ComposerWrap, <<"Ready">>, "chat-status", [{wrap, true}, {hexpand, true}]),
    %% Configure hidden panels/controls before the first native layout; showing
    %% the window first can permanently inflate its initial requested height.
    ui(Stop, {show, false}), ui(Check, {show, false}), ui(Recover, {show, false}),
    ui(Window, {show, true}), ui(Composer, {focus, true}),
    Shared = #{connection => Connection, indexed => Indexed, direct => Direct,
        endpoint => Endpoint, token => Token, transcript => Transcript, composer => Composer,
        stop => Stop, check => Check, recover => Recover, send => Send, status => Status},
    {Window, maps:merge(Shared, maps:merge(HeaderWidgets, SelectorWidgets))}.

chat_header(Root, Config) ->
    Sidebar = frame(Root, vertical, "chat-sidebar", [{width, 252}, {vexpand, true}]),
    _ = label(Sidebar, <<"E C A I">>, "chat-brand", []),
    _ = button(Sidebar, <<"＋  New chat"/utf8>>, new, "chat-new"),
    _ = button(Sidebar, <<"New window">>, new_window, "chat-new-window"),
    _ = button(Sidebar, <<"Codex work items">>, workbench, "chat-sidebar-button"),
    _ = create(entry, erm_chat_search, Sidebar, [{placeholder, "Search conversations"},
        {class, "chat-search"}, {data, {action, search}}]),
    _ = label(Sidebar, <<"CONVERSATIONS">>, "chat-section", []),
    History = create(scrolled, erm_chat_history, Sidebar,
        [{vexpand, true}, {hscroll, never}, {vscroll, automatic}]),
    _ = button(Sidebar, <<"↻  Refresh history"/utf8>>, refresh, "chat-sidebar-button"),
    _ = button(Sidebar, <<"Connection">>, connection, "chat-sidebar-button"),
    AuthButton = button(Sidebar, case maps:get(token, Config, <<>>) of
        <<>> -> <<"Sign in">>; _ -> <<"Disconnect">> end, auth_button, "chat-sidebar-button"),
    _ = label(Sidebar, <<"ERM  /  Native GTK">>, "chat-muted", []),
    Main = frame(Root, vertical, "chat-main", [{expand, true}]),
    Header = frame(Main, horizontal, "chat-header", [{hexpand, true}, {spacing, 10}]),
    _ = button(Header, <<"☰"/utf8>>, sidebar, "chat-icon"),
    Personality = button(Header, <<"ECAI  ▾"/utf8>>, selectors, "chat-personality"),
    Title = create(entry, erm_chat_title, Header, [{text, "New chat"},
        {class, "chat-title"}, {hexpand, true}, {data, {action, rename}},
        {tooltip, "Rename conversation: edit the title and press Enter"}]),
    Popout = button(Header, <<"↗"/utf8>>, open_in_new_window, "chat-icon"),
    ui(Popout, [{tooltip, "Open in new window"}, {show, false}]),
    Pin = button(Header, <<"Pin">>, pin, "chat-quiet"),
    _ = button(Header, <<"Delete">>, delete, "chat-quiet"),
    {Main, #{sidebar => Sidebar, history => History, title => Title, personality => Personality,
             pin => Pin, popout => Popout, auth_button => AuthButton}}.

chat_selectors(Main) ->
    Selectors = frame(Main, horizontal, "chat-panel", [{spacing, 16}, {show, false}]),
    PB = frame(Selectors, vertical, "chat-selector", [{hexpand, true}]),
    _ = label(PB, <<"Personality">>, "chat-panel-title", []),
    Personalities = create(listbox, erm_chat_personalities, PB,
        [{items, []}, {height, 130}, {hexpand, true}, {data, {action, personality}}]),
    PrB = frame(Selectors, vertical, "chat-selector", [{hexpand, true}]),
    _ = label(PrB, <<"Project">>, "chat-panel-title", []),
    Projects = create(listbox, erm_chat_projects, PrB,
        [{items, ["No project"]}, {height, 130}, {hexpand, true}, {data, {action, project}}]),
    #{selectors => Selectors, personalities => Personalities, projects => Projects}.

support_header(Root, Config) ->
    Main = frame(Root, vertical, "chat-main", [{expand, true}]),
    Bar = frame(Main, horizontal, "chat-header", [{hexpand, true}, {spacing, 6}]),
    _ = label(Bar, <<"ECAI">>, "support-brand", []),
    _ = label(Bar, <<"Workbench support">>, "support-title", [{hexpand, true}]),
    _ = button(Bar, <<"New chat">>, new, "chat-quiet"),
    Auth = button(Bar, case maps:get(token, Config, <<>>) of
        <<>> -> <<"Sign in">>; _ -> <<"Disconnect">> end, auth_button, "chat-quiet"),
    Card = frame(Main, vertical, "support-context", [{hexpand, true}, {spacing, 5}]),
    Line = frame(Card, horizontal, "support-row", [{spacing, 10}]),
    Stage = label(Line, <<"Reading Workbench…"/utf8>>, "support-stage", [{hexpand, true}, {wrap, true}]),
    _ = label(Line, <<"Local summary">>, "support-private", []),
    Add = button(Line, <<"Add status">>, add_status, "support-add"),
    ui(Add, [{enable, false}, {tooltip, "Copy this summary into your draft for review"}]),
    Next = label(Card, <<>>, "support-next", [{wrap, true}, {width_chars, 1}, {hexpand, true}]),
    Learning = label(Card, <<>>, "support-learning", [{wrap, true}, {width_chars, 1}, {hexpand, true}]),
    {Main, #{auth_button => Auth, stage => Stage, next => Next, learning => Learning, add => Add}}.

support_notice(#state{config = #{token := <<>>}}) ->
    <<"Local help is available. Sign in to ask ECAI.">>;
support_notice(_) ->
    <<"ECAI saves sent messages to your account. Compute charges may apply.">>.

render_sidebar(#state{support = Support} = S) when is_map(Support) -> S;

render_sidebar(S) ->
    Parent = w(history, S), clear(Parent),
    lists:foreach(fun(Id) ->
        case maps:find(Id, S#state.chats) of
            {ok, C} ->
                Meta = maps:get(conversation, C),
                Title = truncate(maps:get(<<"title">>, Meta, <<"New chat">>), 29),
                Pin = case maps:get(<<"pinned">>, Meta, false) of true -> <<"• "/utf8>>; _ -> <<>> end,
                Class = case Id =:= S#state.active of true -> "chat-history active";
                                                        false -> "chat-history" end,
                _ = button(Parent, <<Pin/binary, Title/binary>>, {open, Id}, Class);
            error -> ok
        end
    end, S#state.order), S.

update_mode(S) ->
    Restricted = is_map(S#state.support) andalso maps:get(indexes, S#state.config) =:= none,
    ui(w(indexed, S), {show, not Restricted}),
    ui(w(indexed, S), {enable, S#state.direct andalso not Restricted}),
    ui(w(direct, S), {enable, not S#state.direct}).

render_header(_, #state{support = Support}) when is_map(Support) -> ok;
render_header(Meta, S) ->
    ui(w(popout, S), {show, is_binary(S#state.active)}),
    ui(w(title, S), {text, maps:get(<<"title">>, Meta, <<"New chat">>)}),
    Ref = maps:get(<<"personality_ref">>, Meta, <<"default">>),
    Name = personality_name(Ref, S#state.personalities),
    ui(w(personality, S), {label, <<Name/binary, "  ▾"/utf8>>}),
    ui(w(pin, S), {label, case maps:get(<<"pinned">>, Meta, false) of
                                    true -> <<"Unpin">>; _ -> <<"Pin">> end}).

render_active(S) -> render_active(S, bottom).
render_active(S, Scroll) ->
    C = active_chat(S), Meta = maps:get(conversation, C),
    update_mode(S),
    render_header(Meta, S),
    ui(w(composer, S), {text, maps:get(draft, C, <<>>)}),
    Messages = maps:get(messages, C, []), Pending = maps:get(pending, C, none),
    Parent = w(transcript, S),
    Welcome = Messages =:= [] andalso Pending =:= none andalso maps:get(loaded, C, true),
    Position = case Welcome of true -> 0; false -> scroll_position(Parent, Scroll) end,
    ui(Parent, {follow_bottom, not Welcome}),
    clear(Parent),
    case {Messages, Pending, maps:get(loaded, C, true)} of
        {[], none, true} when is_map(S#state.support) -> support_welcome(Parent);
        {[], none, true} -> welcome(Parent);
        {[], none, false} -> _ = label(Parent, <<"Loading conversation…"/utf8>>, "chat-muted", []);
        _ ->
            Count = maps:get(display_count, C, 100),
            Visible = lists:nthtail(max(0, length(Messages) - Count), Messages),
            case length(Messages) > Count of
                true -> _ = button(Parent, <<"Load earlier messages">>, {earlier, S#state.active}, "chat-quiet");
                false -> ok
            end,
            Local = maps:get(local_replies, C, #{}),
            lists:foreach(fun(M) ->
                render_message(Parent, M, S#state.support),
                case maps:find(maps:get(<<"id">>, M, undefined), Local) of
                    {ok, A} -> render_message(Parent, A, S#state.support);
                    error -> ok
                end
            end, Visible),
            render_pending(Parent, Pending, Messages, S#state.support)
    end,
    Waiting = is_map(Pending) andalso maps:get(state, Pending) =:= waiting,
    Uncertain = is_map(Pending) andalso maps:get(state, Pending) =:= uncertain,
    ui(w(stop, S), {show, Waiting}), ui(w(check, S), {show, Uncertain}),
    ui(w(recover, S), {show, Uncertain}), update_send_control(S),
    ui(w(composer, S), {editable, Pending =:= none}),
    case Position of bottom -> ui(Parent, {scroll_end, true});
                     Value -> ui(Parent, {scroll_value, Value}) end,
    Text = case {Waiting, Uncertain} of
        {true, _} -> <<"ECAI is preparing a reply…"/utf8>>;
        {_, true} -> maps:get(error, Pending, <<"Reply status is unknown. Check reply before sending again.">>);
        _ when is_map_key(local_replies, C) -> <<"Copy unsaved replies before closing this window.">>;
        _ when is_map(S#state.support) -> support_notice(S);
        _ -> <<"Conversations are saved to your ECAI account.">>
    end,
    notice(Text, S).

render_pending(_, none, _, _) -> ok;
render_pending(Parent, P, Messages, Support) ->
    Text = maps:get(text, P), Base = maps:get(baseline, P),
    Present = lists:any(fun(M) -> maps:get(<<"seq">>, M, 0) > Base
        andalso maps:get(<<"role">>, M, <<>>) =:= <<"user">>
        andalso maps:get(<<"content">>, M, <<>>) =:= Text end, Messages),
    case Present of false -> render_message(Parent, #{<<"role">> => <<"user">>, <<"content">> => Text}, Support); true -> ok end,
    _ = label(Parent, case maps:get(state, P) of
        waiting -> <<"●  ECAI is thinking…"/utf8>>;
        uncertain -> <<"Reply pending — check saved history"/utf8>>
    end, "chat-thinking", [{wrap, true}]), ok.

render_message(Parent, M, Support) ->
    Role = maps:get(<<"role">>, M, undefined), Raw = maps:get(<<"content">>, M, <<>>),
    Text = case is_map(Support) andalso Role =:= <<"user">> of
        true -> erm_work_support:display(Raw);
        false -> Raw
    end,
    IsUser = Role =:= <<"user">>,
    Row = frame(Parent, vertical, case IsUser of true -> "chat-message user";
                                                       false -> "chat-message assistant" end,
                [{hexpand, true}, {spacing, 9}]),
    Author = case M of
        #{<<"role">> := <<"user">>} -> <<"You">>;
        _ when is_map(Support) -> <<"ECAI · Workbench guide"/utf8>>;
        #{<<"meta">> := #{<<"retrieval_selection">> := #{<<"mode">> := <<"none">>}}} ->
            <<"ECAI · Direct"/utf8>>;
        #{<<"meta">> := #{<<"fallback">> := <<"model">>}} ->
            <<"ECAI · Model fallback"/utf8>>;
        #{<<"meta">> := #{<<"learning">> := #{<<"count">> := N}}} when is_integer(N), N > 0 ->
            <<"ECAI · Learning"/utf8>>;
        _ -> <<"ECAI">>
    end,
    _ = label(Row, Author, "chat-role", []),
    case maps:get(local_only, M, false) of
        true -> _ = label(Row, <<"ECAI could not save this answer. Copy it before closing this window.">>,
                          "chat-status", [{wrap, true}]);
        false -> ok
    end,
    case IsUser of
        true ->
            _ = label(Row, Text, "chat-user-text", [{wrap, true}, {selectable, true}, {hexpand, true}]),
            _ = button(Row, <<"Copy">>, {copy, Text}, "chat-copy");
        false ->
            Blocks = erm_chat_markdown:blocks(Text),
            RenderRole = case Support of undefined -> Role; _ -> support end,
            lists:foreach(fun(B) -> render_block(Row, B, RenderRole) end, Blocks),
            Actions = frame(Row, horizontal, "chat-actions", [{spacing, 4}]),
            _ = button(Actions, <<"Copy text">>, {copy, erm_chat_markdown:plain(Blocks)}, "chat-copy"),
            _ = button(Actions, <<"Copy Markdown">>, {copy, Text}, "chat-copy")
    end, ok.

review_button(Parent, Block, <<"assistant">>) ->
    case erm_chat_terminal:candidate(Block) of
        {ok, Spec} ->
            _ = button(Parent, <<"Review in terminal…"/utf8>>, {review, Spec}, "chat-terminal"), ok;
        none -> ok
    end;
review_button(_, _, _) -> ok.

render_block(Parent, #{kind := code, text := Text} = B, Role) ->
    Box = frame(Parent, vertical, "chat-code", [{hexpand, true}]),
    Head = frame(Box, horizontal, "chat-code-header", [{spacing, 10}]),
    _ = label(Head, maps:get(lang, B, <<"code">>), "chat-muted", [{hexpand, true}]),
    _ = button(Head, <<"Copy code">>, {copy, Text}, "chat-copy"),
    review_button(Head, B, Role),
    Scroll = create(scrolled, undefined, Box, [{hscroll, automatic}, {vscroll, automatic},
               {height, min(320, 48 + 20 * length(binary:split(Text, <<"\n">>, [global])))}, {hexpand, true}]),
    _ = create(editor, undefined, Scroll, [{text, Text}, {editable, false},
               {wrap, false}, {class, "chat-code-text"}, {hexpand, true}]), ok;
render_block(Parent, #{kind := rule}, _) ->
    _ = frame(Parent, horizontal, "chat-rule", [{height, 1}]), ok;
render_block(Parent, B, Role) ->
    Kind = maps:get(kind, B),
    Class = case Kind of heading -> "chat-heading"; quote -> "chat-quote";
                               list_item -> "chat-list-item"; _ -> "chat-prose" end,
    Markup0 = maps:get(markup, B, erm_chat_markdown:inline(maps:get(text, B, <<>>))),
    Markup = case Kind of
        list_item -> <<(erm_chat_markdown:inline(maps:get(marker, B, <<"•"/utf8>>)))/binary, "  ", Markup0/binary>>;
        _ -> Markup0
    end,
    _ = label(Parent, <<>>, Class, [{markup, Markup}, {wrap, true},
              {selectable, true}, {hexpand, true}, {width_chars, 1}]),
    review_button(Parent, B, Role).

support_welcome(Parent) ->
    Box = frame(Parent, vertical, "support-welcome", [{hexpand, true}, {spacing, 10}]),
    _ = label(Box, <<"How can I help?">>, "support-heading", []),
    _ = label(Box, <<"Ask about your next step or choose a question below. "
                     "Add status copies the summary into your draft for review.">>,
              "support-intro", [{wrap, true}, {width_chars, 1}, {hexpand, true}]),
    [button(Box, Q, {support_question, Q}, "chat-suggestion") ||
        Q <- [<<"How do I start my first work item?">>,
              <<"What should I check when verification fails?">>,
              <<"Why is learning still pending after a merge?">>]],
    ok.

welcome(Parent) ->
    Box = frame(Parent, vertical, "chat-welcome", [{expand, true}, {spacing, 16}]),
    _ = label(Box, <<"What can I help with?">>, "chat-welcome-title", [{align, center}, {wrap, true}]),
    _ = label(Box, <<"Ask ECAI. Continue an idea. Work through a problem.">>, "chat-muted", [{align, center}, {wrap, true}]),
    _ = button(Box, <<"Explain a concept">>, {prompt, <<"Explain this concept clearly, with an example: ">>}, "chat-suggestion"),
    _ = button(Box, <<"Review some code">>, {prompt, <<"Review this code for correctness and edge cases:\n\n">>}, "chat-suggestion"),
    _ = button(Box, <<"Plan my next step">>, {prompt, <<"Help me turn this goal into a concrete next step: ">>}, "chat-suggestion"), ok.

frame(Parent, Orientation, Class, Options) ->
    create(frame, undefined, Parent, [{orient, Orientation}, {class, Class} | Options]).
label(Parent, Text, Class, Options) ->
    create(label, undefined, Parent, [{text, Text}, {class, Class}, {align, start} | Options]).
button(Parent, Text, Action, Class) ->
    create(button, undefined, Parent, [{label, Text}, {class, Class},
        {data, {action, Action}}, {align, start}]).
create(Type, undefined, Parent, Options) -> checked(gtkgs:create(Type, Parent, Options));
create(Type, Name, Parent, Options) -> checked(gtkgs:create(Type, Name, Parent, Options)).
checked({gtkgs_ref, _, _} = Ref) -> Ref;
checked(_) -> error(chat_widget_failed).
ui(Ref, Options) -> case gtkgs:config(Ref, Options) of ok -> ok; _ -> error(chat_widget_failed) end.
clear(Ref) ->
    case gtkgs:read(Ref, children) of
        Children when is_list(Children) -> lists:foreach(fun(C) -> gtkgs:destroy(C) end, Children);
        _ -> ok
    end.
w(Key, S) -> maps:get(Key, S#state.widgets).
notice(Text, S) -> ui(w(status, S), {text, Text}), S#state{notice = Text}.
render_if_active(Id, S) -> case S#state.active =:= Id of true -> render_active(S, preserve); false -> S end.
scroll_position(_, bottom) -> bottom;
scroll_position(_, top) -> 0;
scroll_position(Parent, preserve) ->
    case gtkgs:read(Parent, scroll_at_end) of
        false -> case gtkgs:read(Parent, scroll_value) of N when is_number(N) -> N; _ -> bottom end;
        _ -> bottom
    end.
preserve_draft(Id, S) -> case S#state.active =:= Id of true -> save_draft(S); false -> S end.
update_send_control(S) ->
    C = active_chat(S),
    Ready = maps:get(pending, C, none) =:= none
        andalso maps:get(loaded, C, true) andalso not mutation_busy(S#state.active, S),
    ui(w(send, S), {enable, Ready}),
    case S#state.support of
        undefined -> ok;
        Support -> ui(w(add, S), {enable, Ready andalso maps:is_key(context, Support)})
    end.
mutation_busy(Id, S) -> lists:any(fun(J) ->
    maps:get(context, J) =:= Id andalso is_write(maps:get(kind, J))
end, maps:values(S#state.jobs)).
active_chat(S) -> maps:get(S#state.active, S#state.chats).
put_chat(Id, C, S) -> S#state{chats = maps:put(Id, C, S#state.chats)}.
save_draft(S) ->
    C = active_chat(S),
    case maps:get(pending, C, none) of
        none -> put_chat(S#state.active, C#{draft => read_text(w(composer, S))}, S);
        _ -> S
    end.
read_text(Ref) -> case gtkgs:read(Ref, text) of Text when is_binary(Text) -> Text; _ -> <<>> end.
empty_chat(Id) -> #{conversation => #{<<"id">> => Id, <<"title">> => <<"Conversation">>},
                   messages => [], draft => <<>>, pending => none, loaded => false}.
merge_list(Rows, S) ->
    Chats = lists:foldl(fun(Meta, Cs) ->
        Id = maps:get(<<"id">>, Meta), C = maps:get(Id, Cs, empty_chat(Id)),
        maps:put(Id, C#{conversation => maps:merge(maps:get(conversation, C), Meta)}, Cs)
    end, S#state.chats, Rows),
    Local = [I || I <- S#state.order, not is_binary(I)],
    Busy = [I || {I, C} <- maps:to_list(Chats), maps:get(pending, C, none) =/= none],
    Order = unique(Local ++ [maps:get(<<"id">>, R) || R <- Rows] ++ Busy),
    S#state{chats = Chats, order = Order}.
valid_conversations(Rows) when is_list(Rows) ->
    [R || R <- Rows, is_map(R), is_binary(maps:get(<<"id">>, R, undefined))];
valid_conversations(_) -> [].
valid_messages(Rows) when is_list(Rows) ->
    [R || R <- Rows, is_map(R), is_binary(maps:get(<<"content">>, R, undefined)),
          is_integer(maps:get(<<"seq">>, R, 0))];
valid_messages(_) -> [].
merge_messages(Old, New) ->
    BySeq = maps:from_list([{maps:get(<<"seq">>, M, 0), M} || M <- Old ++ New]),
    [M || {_, M} <- lists:keysort(1, maps:to_list(BySeq))].
max_seq(Ms) -> lists:foldl(fun(M, N) -> max(N, maps:get(<<"seq">>, M, 0)) end, 0, Ms).
unique(List) -> lists:reverse(element(1, lists:foldl(fun(I, {Acc, Seen}) ->
    case maps:is_key(I, Seen) of true -> {Acc, Seen}; false -> {[I | Acc], Seen#{I => true}} end
end, {[], #{}}, List))).
nth0(I, List) when I < length(List) -> lists:nth(I + 1, List);
nth0(_, _) -> undefined.
personality_name(<<"default">>, _) -> <<"ECAI">>;
personality_name(Ref, Items) ->
    case [maps:get(<<"name">>, I, Ref) || I <- Items, maps:get(<<"ref">>, I) =:= Ref] of
        [Name | _] -> Name; [] -> truncate(Ref, 24)
    end.
message(Text) ->
    try unicode:characters_to_binary(Text) of
        Bin when is_binary(Bin), byte_size(Bin) =< 16384 ->
            case string:trim(Bin) of <<>> -> {error, <<"Write a message first.">>}; _ -> {ok, Bin} end;
        Bin when is_binary(Bin) -> {error, <<"ECAI messages are limited to 16 KiB. Shorten this message.">>};
        _ -> {error, <<"The message contains invalid Unicode.">>}
    catch _:_ -> {error, <<"The message contains invalid Unicode.">>} end.
to_binary(T) -> case unicode:characters_to_binary(T) of B when is_binary(B) -> B; _ -> <<>> end.
truncate(Bin, Limit) ->
    Chars = unicode:characters_to_list(Bin),
    case length(Chars) > Limit of
        true -> unicode:characters_to_binary(lists:sublist(Chars, Limit) ++ [16#2026]);
        false -> Bin
    end.
error_text(E) when is_map(E) -> maps:get(message, E, <<"ECAI request failed. Refresh to check saved history.">>);
error_text(_) -> <<"ECAI request failed. Refresh to check saved history.">>.
origin(C) -> maps:with([scheme, host, port], C).
is_write(K) -> lists:member(K, [create, send, update, delete]).
cancel_job(Ref, S) ->
    case maps:take(Ref, S#state.jobs) of
        error -> S;
        {J, Rest} -> exit(maps:get(pid, J), kill),
            erlang:demonitor(maps:get(monitor, J), [flush]), S#state{jobs = Rest}
    end.
cancel_jobs(S) -> maps:foreach(fun(_, J) ->
    exit(maps:get(pid, J), kill), erlang:demonitor(maps:get(monitor, J), [flush])
end, S#state.jobs).
public_status(S) -> #{visible => S#state.visible, active =>
    case S#state.active of Id when is_binary(Id) -> Id; _ -> new_chat end,
    mode => case S#state.direct of true -> direct; false -> indexed end,
    conversations => maps:size(S#state.chats), requests => maps:size(S#state.jobs),
    pending => length([ok || C <- maps:values(S#state.chats), maps:get(pending, C, none) =/= none]),
    credentials_configured => maps:get(token, S#state.config, <<>>) =/= <<>>,
    login_modal => S#state.login_open,
    message_count => length(maps:get(messages, active_chat(S), []))}.
prepare(Options) ->
    Env = application:get_env(erm, chat, #{}),
    C0 = maps:merge(env_options(), case is_map(Env) of true -> Env; false -> #{} end),
    C = maps:merge(C0, Options),
    Api = maps:get(api_module, C, erm_chat_api),
    case is_atom(Api) of
        false -> {error, invalid_api_module};
        true -> case erm_chat_api:config(C) of
            {ok, Config} -> {ok, Config, Api};
            {error, E} -> {error, E}
        end
    end.
env_options() ->
    lists:foldl(fun({Name, Key}, Acc) -> case os:getenv(Name) of
        false -> Acc; Value -> Acc#{Key => unicode:characters_to_binary(Value)} end
    end, #{}, [{"ECAI_API_URL", base_url}, {"ECAI_API_TOKEN", token}]).
ensure_backend() ->
    try
        case whereis(gtknode4_sup) of
            undefined -> case erm_sup:start_gtknode4_on_demand() of
                {ok, _} -> ok; {error, {already_started, _}} -> ok; E -> throw(E) end;
            _ -> ok
        end,
        gtknode4:await_ready(15000)
    catch _:_ -> {error, gtk_unavailable} end.
require_backend() ->
    try gtknode4:status() of
        #{ready := true, capabilities := #{chat_ui := V}} when V >= 2 -> ok;
        #{ready := true} -> {error, {gtknode4_rebuild_required, chat_ui}};
        _ -> {error, gtk_not_ready}
    catch _:_ -> {error, gtk_unavailable} end.
install_stylesheet(Instance) ->
    Path = case code:priv_dir(erm) of
        {error, _} -> filename:join(["apps", "erm", "priv", "chat", "chat.css"]);
        Priv -> filename:join([Priv, "chat", "chat.css"])
    end,
    case file:read_file(Path) of
        {ok, CSS} -> gtkgs:set_stylesheet(Instance, CSS);
        _ -> {error, chat_stylesheet_missing}
    end.
safe(Fun) -> try Fun() catch _:_ -> ok end.
