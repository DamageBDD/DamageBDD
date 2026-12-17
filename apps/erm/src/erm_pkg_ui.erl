%% Native local ERM client. The node is a trusted release setting, never GUI input.
-module(erm_pkg_ui).
-behaviour(gen_server).
-export([show/0, close/0, start_link/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(PAGE, 12).
-define(EDGES, 6).

show() ->
    case whereis(?MODULE) of
        undefined ->
            case whereis(gtkgs) of
                undefined -> _ = erm_sup:start_gtknode4_on_demand();
                _ -> ok
            end,
            case gtknode4:await_ready(5000) of
                ok -> open();
                Error -> Error
            end;
        Pid -> gen_server:call(Pid, show)
    end.

open() ->
    Result = case whereis(erm_sup) of
        undefined -> gen_server:start({local, ?MODULE}, ?MODULE, [], []);
        Sup -> supervisor:start_child(Sup, #{id => ?MODULE, restart => temporary,
                                             start => {?MODULE, start_link, []}})
    end,
    case Result of
        {ok, _} -> ok;
        {error, {already_started, Pid}} -> gen_server:call(Pid, show);
        Error -> Error
    end.

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
close() ->
    case whereis(?MODULE) of undefined -> ok; P -> gen_server:stop(P) end.

init([]) ->
    process_flag(trap_exit, true),
    _ = erm_log:ensure_handler(),
    Target = application:get_env(erm, pkg_damage_node, node()),
    S = #{target => Target, monitor => monitor(process, gtkgs:server()),
          job => idle, query => <<>>, search => none, view => installed, page => 0,
          selected => undefined, overview => undefined, detail => undefined, edge => 0,
          catalog => undefined, plan => undefined},
    window(Target),
    {ok, request(overview, S)}.

handle_call(show, _, S) -> {reply, gtkgs:config(pkg_window, {show,true}), S};
handle_call(_, _, S) -> {reply, {error, unsupported}, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info({gtkgs, pkg_window, E, _, _}, S) when E =:= destroy; E =:= hidden ->
    {stop, normal, S};
handle_info({'DOWN', Ref, process, _, _}, #{monitor := Ref} = S) -> {stop, normal, S};
handle_info({gtkgs, pkg_search, change, _, [#{text := T}]}, S) ->
    {noreply, S#{search := erlang:start_timer(140, self(), {search,T})}};
handle_info({timeout, Ref, {search,T}}, #{search := Ref} = S) ->
    Query = string:lowercase(T),
    case Query =:= maps:get(query,S) of
        true -> {noreply,S#{search := none}};
        false -> {noreply, browse(S#{query := Query, page := 0, search := none})}
    end;
handle_info({gtkgs, pkg_repo_query, keypress, _, ['Return', _]}, S) ->
    {noreply,click(repo_search,S)};
handle_info({expire, Ref}, #{plan := #{ref := Ref},job := idle} = S) ->
    Next = resume(S),
    set(pkg_message,{label,"Draft expired. Review a new plan to continue."}),
    {noreply,Next};
handle_info({expire, Ref} = Msg, #{plan := #{ref := Ref}} = S) ->
    erlang:send_after(500,self(),Msg),
    {noreply,S};
handle_info({gtkgs, _, click, Action, _}, S) -> {noreply, click(Action,S)};
handle_info({result, Pid, Result}, #{job := {Pid, Ref, Action}} = S) ->
    demonitor(Ref, [flush]),
    busy(false),
    {noreply, finish(Action, Result, S#{job := idle})};
handle_info({'DOWN', Ref, process, _, _}, #{job := {_, Ref, _}} = S) ->
    busy(false),
    {noreply, failed(unavailable, S#{job := idle})};
handle_info(_, S) -> {noreply, S}.

terminate(_, S) ->
    cancel(S),
    try gtkgs:destroy(pkg_window), gtkgs:remove_stylesheet(pkg_style)
    catch _:_ -> ok end.

cancel(#{job := idle}) -> ok;
cancel(#{job := {Pid, Ref, _}}) -> demonitor(Ref, [flush]), exit(Pid, kill).

%% Only the current worker can paint. A replacement selection discards a slow
%% detail request. Scans and checks remain single-flight.
request(Action, #{target := Target} = S) ->
    cancel(S),
    busy(true),
    set(pkg_message, {label, progress(Action)}),
    Owner = self(),
    {Pid,Ref} = spawn_monitor(fun() ->
        Result = try run(Target, Action) catch _:_ -> {error, unavailable} end,
        Owner ! {result, self(), Result}
    end),
    S#{job := {Pid,Ref,Action}}.

progress(overview) -> "Opening inventory…";
progress(sync) -> "Reading pacman databases…";
progress({detail,_,_}) -> "Loading dependencies…";
progress({verify,_,_}) -> "Running pacman check…";
progress({search,_,_}) -> "Searching cached repositories…";
progress({plan,_,_,_}) -> "Preparing package plan…";
progress({review,_}) -> "Opening local review…".

run(Target, overview) ->
    case backend(Target, overview, []) of
        {error, not_synced} -> run(Target, sync);
        Result -> Result
    end;
run(Target, sync) -> backend(Target, sync, []);
run(Target, {plan, Id, Action, Name}) -> backend(Target, plan, [Id,Action,Name]);
run(Target, {review, Ticket}) when Target =:= node() -> open_review(Ticket);
run(Target, {Action, Snapshot, Arg}) -> backend(Target, Action, [Snapshot, Arg]).

backend(Target, F, Args) when Target =:= node() ->
    case whereis(damage_pkg) of
        undefined ->
            case application:ensure_all_started(damage_pkg) of
                {ok,_} -> apply(damage_pkg_view, F, Args);
                _ -> {error, unavailable}
            end;
        _ -> apply(damage_pkg_view, F, Args)
    end;
backend(Target, F, Args) ->
    case lists:member(Target, nodes(connected)) of
        true -> erpc:call(Target, damage_pkg_view, F, Args, 125000);
        false -> {error, node_disconnected}
    end.

finish({search,Id,Q}, {ok,#{results := Results,truncated := More}},
       #{overview := #{snapshot := Id}} = S) when is_list(Results), is_boolean(More) ->
    message(),
    catalog(#{query => Q, items => Results, more => More, page => 0}, S);
finish({plan,Id,Action,Name}, {ok,#{snapshot := Id,action := Action,name := Name,ticket := T} = Plan},
       #{overview := #{snapshot := Id}} = S) ->
    case valid_ticket(T) of
        true -> review(Plan,S);
        false -> failed(invalid_ticket,S)
    end;
finish({review,_}, Result, S) ->
    set(pkg_upgrade,{enable,false}),
    Msg = case Result of
        ok -> "Review requested. Complete the local prompts, then refresh the inventory.";
        _ -> "Could not open local review. Copy the command and run it on this machine."
    end,
    set(pkg_message,{label,Msg}),
    S;
finish(_, {error,Reason}, S) when Reason =:= inventory_changed; Reason =:= snapshot_changed ->
    failed(Reason,S);
finish(A, {error,Reason}, S) when element(1,A) =:= plan; element(1,A) =:= search ->
    set(pkg_message,{label,request_error(Reason)}),
    S;
finish({detail, _, N}, {ok, #{name := N} = D}, #{selected := N} = S) ->
    message(),
    graph(S#{detail := D, edge := 0});
finish(Action, {ok, #{snapshot := _, updates := Count} = O}, S) ->
    message(),
    View = case Action =:= overview andalso Count > 0 of
        true -> updates;
        false -> maps:get(view,S)
    end,
    summary(O),
    browse(S#{view := View, overview := O, detail := undefined, plan := undefined, catalog := undefined});
finish(_, {error, Reason}, S) -> failed(Reason, S);
finish(_, _, S) -> failed(invalid_reply, S).

failed(Reason, S) ->
    _ = gtkgs:destroy(pkg_rows),
    _ = gtkgs:destroy(pkg_panel),
    set(pkg_meta, {label, "No current inventory"}),
    set(pkg_message, {label, failure(Reason)}),
    [set(K,{enable,false}) || K <- [pkg_upgrade,pkg_find,pkg_database]],
    set(pkg_db_status, {label,""}),
    [set(Id, [{enable,false},{label,Text}]) || {Id,Text} <- tabs()],
    [set(Id, {enable,false}) || Id <- [pkg_next,pkg_prev]],
    set(pkg_page, {label,"—"}),
    S#{overview := undefined, selected := undefined, detail := undefined, page := 0, plan := undefined, catalog := undefined}.

failure(node_disconnected) -> "Configured Damage node is disconnected. Reconnect it and refresh.";
failure(Reason) when Reason =:= snapshot_changed; Reason =:= inventory_changed -> "Inventory changed. Refresh before checking again.";
failure(pacman_missing) -> "Pacman unavailable. Check the selected Arch node.";
failure(database_locked) -> "Pacman is busy. Refresh once the transaction finishes.";
failure(Reason) -> io_lib:format("Inventory unavailable (~p). Check the node and refresh.",[Reason]).

request_error(held_package) -> "Check pacman ignore rules and release the hold before continuing.";
request_error(not_available) -> "This package is unavailable in the cached repositories.";
request_error(already_installed) -> "Already installed. Refresh to see the installed package.";
request_error(version_changed) -> "Reinstall requires the same version. Review a full upgrade first.";
request_error(no_changes) -> "No package changes found in the local cache.";
request_error(holds_not_enabled) -> "Run sudo /usr/local/libexec/erm-pkg-hold enable on the node first.";
request_error(database_mismatch) -> "Set damage_pkg dbpath to the DBPath reported by pacman-conf.";
request_error(plan_failed) -> "Preview failed. Check the node logs for damage_pkg or run erm-pkg diagnose.";
request_error(invalid_holds) -> "Check the ERM holds file on the selected machine.";
request_error(invalid_request) -> "Use a package name with letters, numbers or _ + . @ -";
request_error(database_locked) -> failure(database_locked);
request_error(Reason) -> io_lib:format("Cannot prepare this request (~p). Refresh or choose a different package.",[Reason]).

message() -> set(pkg_message,{label,"Pacman cache   ·   Package changes require separate local approval"}).

click(refresh, #{job := idle} = S) -> request(sync, S);
click(_, #{overview := undefined} = S) -> S;
click({draft,Action,N}, #{job := idle, plan := undefined,overview := #{snapshot := Id}} = S) ->
    request({plan,Id,Action,N},S);
click({open_review,Ref}, #{job := idle,target := T,plan := #{ref := Ref,ticket := Ticket,deadline := D}} = S)
        when T =:= node() ->
    case erlang:monotonic_time(second) < D andalso valid_ticket(Ticket) of
        true -> request({review,Ticket},S);
        false -> resume(S)
    end;
click(cancel_review, #{job := idle} = S) -> resume(S);
click(close_catalog, #{job := idle} = S) -> resume(S#{catalog := undefined});
click(find, #{job := idle} = S) ->
    message(),
    catalog(#{query => <<>>, items => [], more => false, page => 0},S);
click(repo_search, #{job := idle,catalog := C,plan := undefined,overview := #{snapshot := Id}} = S) when is_map(C) ->
    case string:trim(gtkgs:read(pkg_repo_query,text)) of
        Q when is_binary(Q), byte_size(Q) >= 2, byte_size(Q) =< 80 ->
            set(pkg_repo_search,{setfocus,true}),
            request({search,Id,Q},S);
        _ -> set(pkg_message,{label,"Use 2 to 80 characters for repository search."}), S
    end;
click({repo_page,Delta}, #{job := idle,catalog := #{page := Page} = C,plan := undefined} = S) ->
    catalog(C#{page := Page+Delta},S);
click({filter, View}, S) -> browse(S#{view := View, page := 0});
click({page, Delta}, #{page := Page} = S) -> browse(S#{page := Page+Delta, selected := undefined});
click({select,N}, S) -> browse(S#{selected := N});
click({jump,N}, #{overview := #{packages := Ps}} = S) ->
    case gtkgs:read(pkg_search,text) of
        <<>> -> ok;
        _ -> set(pkg_search,{text,<<>>})
    end,
    Pos = length(lists:takewhile(fun(P) -> maps:get(name,P) =/= N end, Ps)),
    browse(S#{view := installed, query := <<>>, search := none,
              page := Pos div ?PAGE, selected := N});
click({edge, Delta}, #{edge := E, detail := D, plan := undefined, catalog := undefined} = S) when is_map(D) ->
    graph(S#{edge := E+Delta});
click({verify,Check}, #{job := idle, overview := #{snapshot := Id}} = S) ->
    request({verify,Id,Check}, S);
click(_, S) -> S.

browse(#{overview := undefined} = S) -> S;
browse(#{job := {_,_,Action}} = S) when element(1, Action) =/= detail; is_atom(Action) -> S;
browse(#{plan := P,catalog := C} = S) when P =/= undefined; C =/= undefined ->
    browse(S#{plan := undefined, catalog := undefined, detail := undefined});
browse(#{view := View, page := Page, query := Q, selected := Old,
         overview := #{packages := Ps, snapshot := Snap}} = S) ->
    Display = case View of
        held ->
            Installed = maps:from_list([{maps:get(name,P),P} || P <- Ps]),
            [maps:get(N,Installed,#{name => N,orphan => true}) ||
                N <- maps:get(managed_holds,maps:get(overview,S),[])];
        _ -> Ps
    end,
    Matches = [P || #{name := N} = P <- Display, included(View, P),
                    Q =:= <<>> orelse binary:match(string:lowercase(N), Q) =/= nomatch],
    {Offset,Last,Items} = slice(Matches, Page, ?PAGE),
    N = case lists:member(Old,[maps:get(name,P) || P <- Items]) of
        true -> Old;
        false -> case Items of [] -> undefined; [#{name := Name}|_] -> Name end
    end,
    rows(Items,Offset,Last,N,View),
    Next = S#{selected := N,page := Offset},
    case lists:any(fun(P) -> maps:get(name,P) =:= N andalso maps:is_key(orphan,P) end, Items) of
        true ->
            cancel(S), busy(false), message(),
            Body = panel(),
            label(Body,N,"name"),
            label(Body,"This held package is no longer installed.","muted"),
            btn(Body,pkg_hold,"Unhold",{draft,unhold,N},""),
            Next#{job := idle, detail := undefined};
        false -> inspect(N,Snap,Next)
    end.

inspect(N,Snap,Next) ->
    case {N,maps:get(detail,Next)} of
        {undefined,_} ->
            cancel(Next), busy(false), message(),
            _ = gtkgs:destroy(pkg_panel),
            Next#{job := idle, detail := undefined};
        {N,#{name := N}} -> Next;
        _ ->
            _ = gtkgs:destroy(pkg_panel),
            request({detail,Snap,N}, Next#{detail := undefined})
    end.

slice(L, P, Size) ->
    Last = max(0,(length(L)-1) div Size),
    Now = max(0,min(Last,P)),
    {Now, Last, lists:sublist(L, Now*Size+1, Size)}.

included(installed, _) -> true;
included(held, _) -> true;
included(updates, P) -> maps:get(upgrade,P) =/= <<>>;
included(affected, P) -> maps:get(affected,P).

tabs() -> [{installed,"Installed"}, {updates,"Pending"}, {affected,"Affected"}, {held,"Held"}].

panel() ->
    _ = gtkgs:destroy(pkg_panel),
    set(pkg_details,{scroll_y,0}),
    w(frame,pkg_panel,pkg_details,[{orient,vertical},{spacing,14},{class,"body"}]).

resume(#{catalog := C} = S) when is_map(C) ->
    message(),
    catalog(C,S);
resume(S) ->
    browse(S#{plan := undefined, detail := undefined}).

catalog(#{query := Q,items := Items,page := Page,more := More} = C,
        #{overview := #{packages := Packages}} = S) ->
    set(pkg_upgrade,{enable,true}),
    Body = panel(),
    H = row(Body,8,""),
    w(label,undefined,H,[{label,"Repository search"},{hexpand,true},{align,fill},{class,"heading"}]),
    btn(H,pkg_repo_close,"Back",close_catalog,""),
    Search = row(Body,10,""),
    w(entry,pkg_repo_query,Search,[{placeholder,"Search by package name…"},{text,Q},
        {hexpand,true},{width_chars,12},{setfocus,true}]),
    btn(Search,pkg_repo_search,"Search",repo_search,"accent"),
    {Now,Last,Ps} = slice(Items,Page,8),
    Info = case {Q,Ps,More} of
        {<<>>,_,_} -> "Enter at least two characters to search the pacman cache.";
        {_,[],_} -> "No matching packages.";
        {_,_,true} -> "Showing the first 50 results. Narrow your search for more.";
        {_,[_],false} when length(Items) =:= 1 -> "1 matching package";
        _ -> [num(length(Items))," matching packages"]
    end,
    Head = row(Body,8,""),
    w(label,undefined,Head,[{label,Info},{hexpand,true},{align,fill},{class,"muted"}]),
    case Last of
        0 -> ok;
        _ ->
            btn(Head,undefined,"‹",{repo_page,-1},"",[{enable,Now > 0}]),
            label(Head,[num(Now+1)," / ",num(Last+1)],"muted"),
            btn(Head,undefined,"›",{repo_page,1},"",[{enable,Now < Last}])
    end,
    Names = maps:from_keys([N || #{name := N} <- Packages],true),
    [begin
        R = row(Body,12,"item"),
        w(label,undefined,R,[{label,N},{class,"plain"},{hexpand,true},{align,fill}]),
        label(R,[Repo,"   ·   ",V],"muted"),
        case maps:is_key(N,Names) of
            true -> btn(R,undefined,"Installed",{jump,N},"");
            false -> btn(R,undefined,"Install",{draft,install,N},"")
        end
    end || #{name := N,version := V,repo := Repo} <- Ps],
    S#{catalog := C#{page := Now}, plan := undefined, detail := undefined}.

review(#{action := A,name := N,version := V,candidate := To,targets := Ts,
         warnings := Warnings,ticket := T,expires_at := Until} = P,#{target := Dest} = S) ->
    set(pkg_upgrade,{enable,false}),
    Body = panel(),
    Heading = row(Body,10,""),
    label(Heading,"REVIEW","tag"),
    label(Heading,["Expires   ",date(Until)],"muted"),
    label(Body,[verb(A),"  ",N],"name"),
    case {V,To} of
        {<<>>,<<>>} -> ok;
        {<<>>,_} -> label(Body,["Candidate    ",To],"plain");
        {_,<<>>} -> label(Body,["Installed    ",V],"plain");
        _ -> label(Body,["Installed    ",V,"    →    ",To],"plain")
    end,
    [w(label,undefined,Body,[{label,W},{align,fill},{max_width_chars,70},{wrap,true},
                              {class,"pending"}]) || W <- Warnings],
    case Ts of
        [] -> ok;
        _ ->
            label(Body,["Planned targets    ",num(length(Ts))],"heading"),
            Scroll = w(scrolled,undefined,Body,[{height,min(180,length(Ts)*38+10)},{orient,vertical}]),
            List = w(frame,undefined,Scroll,[{orient,vertical},{class,"item"}]),
            %% One text buffer keeps large system upgrades cheap to render.
            Lines = [[Name,"   ·   ",Ver] || #{name := Name,version := Ver} <- Ts],
            w(label,undefined,List,[{label,lists:join("\n\n",Lines)},{align,fill},{selectable,true}])
    end,
    label(Body,"Local approval","heading"),
    Text = case Dest =:= node() of
        true -> "Open a local review or copy this command to a terminal. Confirm there, then refresh.";
        false -> "Run this command on the selected node, confirm there, then refresh."
    end,
    w(label,undefined,Body,[{label,Text},{max_width_chars,72},{wrap,true},{align,fill},{class,"muted"}]),
    w(entry,pkg_command,Body,[{text,[<<"/usr/local/bin/erm-pkg review ">>,T]},{editable,false},
        {width_chars,18},{hexpand,true},{accessible_label,"Local review command"}]),
    Actions = row(Body,10,""),
    Ref = make_ref(),
    case Dest =:= node() of
        true -> btn(Actions,pkg_review,"Open local review",{open_review,Ref},"accent");
        false -> ok
    end,
    btn(Actions,pkg_cancel,"Cancel",cancel_review,""),
    set(pkg_message,{label,"Draft only   ·   Cancel closes this preview. Package changes require local confirmation."}),
    Left = max(0,min(300,Until-erlang:system_time(second))),
    erlang:send_after(Left*1000,self(),{expire,Ref}),
    S#{plan := P#{ref => Ref, deadline => erlang:monotonic_time(second)+Left}}.

verb(install) -> "Install";
verb(reinstall) -> "Reinstall";
verb(remove) -> "Uninstall";
verb(hold) -> "Hold";
verb(unhold) -> "Unhold";
verb(upgrade) -> "Full system upgrade".

valid_ticket(T) when is_binary(T), byte_size(T) >= 32, byte_size(T) =< 2048 ->
    re:run(T,<<"^[A-Za-z0-9_-]+$">>,[{capture,none},dollar_endonly]) =:= match;
valid_ticket(_) -> false.

%% Launch only a local desktop handler after an explicit click. Never pass
%% commands or credentials to a shell, a remote VM, or the GTK process.
open_review(T) ->
    true = valid_ticket(T),
    Port = open_port({spawn_executable,"/usr/bin/gio"},[binary,use_stdio,stderr_to_stdout,
        exit_status,{args,["open","erm-pkg://review/" ++ binary_to_list(T)]}]),
    receive
        {Port,{exit_status,0}} -> ok;
        {Port,{exit_status,_}} -> {error,unavailable}
    after 8000 -> port_close(Port), {error,timeout}
    end.

window(Target) ->
    ok = gtkgs:set_stylesheet(pkg_style, css()),
    Win = w(window,pkg_window,gtkgs:server(),[{title,"ERM Packages"},{wm_class,"erm_packages"},
        {wm_instance,"erm_packages"},{width,1170},{height,770},{min_width,820},
        {min_height,540},{class,"erm_pkg"},{show,false}]),
    Root = col(Win,0,""),
    Top = row(Root,14,"bar"),
    label(Top,"Packages","title"),
    label(Top,"ARCH","tag"),
    Node = case Target of
        T when T =:= node() -> "Local system";
        T when is_atom(T) -> atom_to_binary(T);
        _ -> "Invalid node"
    end,
    label(Top,Node,"muted"),
    w(label,pkg_meta,Top,[{hexpand,true},{align,'end'},{class,"muted"}]),
    btn(Top,pkg_refresh,"Refresh",refresh,""),
    btn(Top,pkg_upgrade,"Full upgrade",{draft,upgrade,<<>>},""),
    btn(Top,pkg_find,"Find packages",find,"accent"),
    Filters = row(Root,8,"tabs"),
    [btn(Filters,Key,Text,{filter,Key},"tab") || {Key,Text} <- tabs()],
    w(label,pkg_db_status,Filters,[{align,'end'},{hexpand,true},{class,"muted"}]),
    btn(Filters,pkg_database,"Check database",{verify,database},""),
    Main = w(frame,undefined,Root,[{orient,horizontal},{expand,true}]),
    Left = w(frame,undefined,Main,[{orient,vertical},{width,348},{hexpand,false},{spacing,12},{class,"rail"}]),
    w(entry,pkg_search,Left,[{placeholder,"Filter packages…"},{change_events,true},
        {hexpand,true},{width_chars,10}]),
    w(scrolled,pkg_inventory,Left,[{orient,vertical},{vexpand,true},{hscroll,automatic}]),
    Pager = row(Left,8,""),
    btn(Pager,pkg_prev,"Previous",{page,-1},""),
    w(label,pkg_page,Pager,[{align,center},{hexpand,true},{class,"muted"}]),
    btn(Pager,pkg_next,"Next",{page,1},""),
    w(scrolled,pkg_details,Main,[{orient,vertical},{expand,true},{hscroll,automatic}]),
    w(label,pkg_message,Root,[{align,fill},{class,"foot"},{wrap,true}]),
    set(Win,{show,true}).

busy(Bool) ->
    [set(Key,{enable,not Bool}) || Key <- [pkg_refresh,pkg_database,pkg_upgrade,pkg_find]],
    set(pkg_details,{enable,not Bool}).

summary(#{snapshot := Id, scanned_at := Time, database := Db} = O) ->
    set(pkg_meta,[{label,["Scan   ",date(Time),"    ·    ",short(Id,10)]},{tooltip,Id}]),
    Counts = O#{held => length(maps:get(managed_holds,O,[]))},
    [set(Key,[{enable,true},{label,[Text,"    ",num(maps:get(Key,Counts))]}]) || {Key,Text} <- tabs()],
    check_label(pkg_db_status,"Database",Db).

check_label(Key,Text,#{status := State,reason := Reason,checked_at := At}) ->
    Stamp = case At of 0 -> ""; _ -> ["   ·   ",date(At)] end,
    set(Key,[{label,[Text,"   ",caption(State),Stamp]},{classes,colour(State)},
             {tooltip,Reason}]).

date(Unix) ->
    {{Y,M,D},{H,Min,_}} = calendar:system_time_to_universal_time(Unix,second),
    io_lib:format("~4..0B-~2..0B-~2..0B  ~2..0B:~2..0B UTC",[Y,M,D,H,Min]).
caption(unchecked) -> "Unchecked";
caption(passed) -> "Passed";
caption(failed) -> "Failed".
colour(unchecked) -> "muted";
colour(passed) -> "ok";
colour(failed) -> "bad".

rows(Items,Page,Last,Selected,Tab) ->
    [set(Key,{classes,case Key =:= Tab of true -> "active"; false -> "tab" end})
        || {Key,_} <- tabs()],
    _ = gtkgs:destroy(pkg_rows),
    Box = w(frame,pkg_rows,pkg_inventory,[{orient,vertical},{spacing,6}]),
    case Items of
        [] -> label(Box,"No matching packages","muted");
        _ -> [package_row(Box,P,Selected) || P <- Items]
    end,
    set(pkg_prev,{enable, Page > 0}),
    set(pkg_next,{enable, Page < Last}),
    set(pkg_page,{label,[num(Page+1)," / ",num(Last+1)]}).

package_row(Parent,#{name := Name, orphan := true},Selected) ->
    package_row(Parent,#{name => Name,version => <<"Absent">>,upgrade => <<>>,files => #{status => unchecked}},Selected);
package_row(Parent,#{name := Name, version := V, upgrade := U, files := #{status := F}},Selected) ->
    Class = case Name =:= Selected of true -> "chosen"; false -> "package" end,
    Row = row(Parent,6,Class),
    btn(Row,undefined,short(Name,17),{select,Name},"pick",[{tooltip,Name}]),
    Info = case U of <<>> -> V; _ -> [V," → ",U] end,
    Badge = case U of <<>> -> short(V,13); _ -> ["↑ ",short(U,13)] end,
    C = case U of <<>> -> "muted"; _ -> "pending" end,
    w(label,undefined,Row,[{label,Badge},{tooltip,Info},{class,C},{hexpand,true},{align,'end'}]),
    case F of unchecked -> ok; passed -> label(Row,"✓","ok"); failed -> label(Row,"×","bad") end.

graph(#{overview := #{packages := Ps}, edge := Page,
        detail := #{name := Name, requires := Reqs, provides := Gives, dependents := Users}} = S) ->
    #{version := Version, upgrade := Up, files := Files} = P =
        hd([Item || #{name := N} = Item <- Ps, N =:= Name]),
    Targets = lists:append([targets(R) || R <- Reqs]),
    Source = [{N,N} || N <- Users],
    Last = max(0,(max(length(Targets),length(Source))-1) div ?EDGES),
    Offset = min(Last,max(0,Page)),
    Body = panel(),
    w(label,undefined,Body,[{label,Name},{align,fill},{class,"name"}]),
    Release = row(Body,14,""),
    label(Release,["Installed    ",Version],"plain"),
    case Up of
        <<>> -> label(Release,"No pending upgrade","muted");
        _ -> label(Release,["→    ",Up,"  ",lists:join(" ",maps:get(upgrade_flags,P,[]))],"pending")
    end,
    Actions = row(Body,10,""),
    btn(Actions,pkg_reinstall,"Reinstall",{draft,reinstall,Name},""),
    case maps:get(held,P,false) of
        true -> btn(Actions,pkg_hold,"Unhold",{draft,unhold,Name},""),
                label(Release,"Held","pending");
        false -> btn(Actions,pkg_hold,"Hold",{draft,hold,Name},""),
                 case maps:get(excluded,P,false) of
                     true -> label(Release,"Ignored by pacman","pending");
                     _ -> ok
                 end
    end,
    btn(Actions,pkg_remove,"Uninstall",{draft,remove,Name},"bad"),
    Status = row(Body,12,"status"),
    w(label,pkg_file_status,Status,[{hexpand,true},{align,fill}]),
    check_label(pkg_file_status,"File presence",Files),
    btn(Status,pkg_files,"Check files",{verify,{files,Name}},""),
    Header = row(Body,10,""),
    w(label,undefined,Header,[{label,"Dependency graph"},{hexpand,true},{align,fill},{class,"heading"}]),
    case Last of
        0 -> ok;
        _ ->
            btn(Header,undefined,"‹",{edge,-1},"",[{enable,Offset > 0}]),
            label(Header,[num(Offset+1)," / ",num(Last+1)],"muted"),
            btn(Header,undefined,"›",{edge,1},"",[{enable,Offset < Last}])
    end,
    Tree = row(Body,10,"tree"),
    branch(Tree,"Required by",Source,Offset),
    label(Tree,"→","arrow"),
    label(Tree,short(Name,16),"root"),
    label(Tree,"→","arrow"),
    branch(Tree,"Requires",Targets,Offset),
    case Gives of
        [] -> ok;
        _ ->
            label(Body,"Provides","heading"),
            w(label,undefined,Body,[{class,"muted"},{label,lists:join("   ·   ",Gives)},
                {max_width_chars,60},{align,fill},{wrap,true}])
    end,
    S#{edge := Offset}.

targets(#{providers := [], spec := Spec}) -> [{undefined,Spec}];
targets(#{providers := Names, spec := Spec}) -> [{N,Spec} || N <- Names].

branch(Tree,Text,Edges,Page) ->
    Col = col(Tree,7,""),
    label(Col,[Text,"    ",num(length(Edges))],"muted"),
    Part = lists:sublist(Edges,Page*?EDGES+1,?EDGES),
    case Part of
        [] -> label(Col,"—","muted");
        _ -> [edge(Col,N,Spec) || {N,Spec} <- Part]
    end.

edge(Col,undefined,Spec) ->
    btn(Col,undefined,["?  ",short(Spec,16)],none,"missing",
        [{enable,false},{tooltip,["Unresolved   ",Spec]}]);
edge(Col,N,Spec) ->
    Text = case N =:= Spec of
        true -> short(N,18);
        false -> [short(N,18),"\n",short(Spec,18)]
    end,
    btn(Col,undefined,Text,{jump,N},"edge",[{tooltip,[N,"   ·   ",Spec]}]).

num(N) -> integer_to_binary(N).
short(Bin,N) when byte_size(Bin) > N -> [string:slice(Bin,0,N-1),"…"];
short(Bin,_) -> Bin.

w(T,undefined,P,O) -> {gtkgs_ref,_,_} = gtkgs:create(T,P,O);
w(T,Key,P,O) -> {gtkgs_ref,_,_} = gtkgs:create(T,Key,P,O).
set(Key,Opts) -> ok = gtkgs:config(Key,Opts).
row(P,Gap,C) -> w(frame,undefined,P,[{class,C},{orient,horizontal},{spacing,Gap}]).
col(P,Gap,C) -> w(frame,undefined,P,[{class,C},{orient,vertical},{spacing,Gap},{hexpand,true}]).
label(P,T,C) -> w(label,undefined,P,[{class,C},{label,T},{valign,center},{align,start}]).
btn(P,Key,T,Data,C) -> btn(P,Key,T,Data,C,[]).
btn(P,Key,T,Data,C,O) -> w(button,Key,P,[{class,C},{label,T},{data,Data},{valign,center}|O]).

css() -> <<
".erm_pkg{background:#101722;color:#eef4fb;font:14px 'Inter','Cantarell',sans-serif;}"
".erm_pkg .bar{background:#151f2e;padding:18px 24px;}"
".erm_pkg .title{font-size:24px;font-weight:800;}"
".erm_pkg .tag{border-radius:5px;background:#1c3f46;color:#7fe4d8;font-size:11px;font-weight:800;padding:4px 8px;}"
".erm_pkg .tabs{padding:10px 24px;background:#151f2e;border-bottom:1px solid #293749;}"
".erm_pkg button,.erm_pkg entry{box-shadow:none;text-shadow:none;border:1px solid #344457;"
"background:#1d2939;color:#eef4fb;padding:7px 14px;border-radius:8px;font-weight:600;}"
".erm_pkg entry{background:#101722;padding:5px 12px;}"
".erm_pkg button.tab{background:transparent;color:#b7c6d9;border-color:transparent;}"
".erm_pkg button.active{background:#263d56;border-color:#426285;color:#cce6ff;}"
".erm_pkg button.accent{background:#76e0d2;color:#0a2425;border-color:transparent;}"
".erm_pkg .rail{background:#151f2e;padding:18px;border-right:1px solid #293749;}"
".erm_pkg .body{padding:21px;}"
".erm_pkg .heading{font-size:17px;font-weight:700;}"
".erm_pkg .name{font-size:27px;font-weight:800;}"
".erm_pkg .item{padding:9px 12px;background:#151f2e;border-radius:9px;}"
".erm_pkg .status{padding:14px 18px;background:#1b293b;border-radius:12px;}"
".erm_pkg .tree{padding:16px;background:#151f2e;border:1px solid #293749;border-radius:12px;}"
".erm_pkg .root{padding:16px;background:#193c42;border:1px solid #4a948c;border-radius:9px;color:#a1f3e7;font-weight:800;}"
".erm_pkg .arrow{font-size:22px;color:#76e0d2;}"
".erm_pkg .chosen,.erm_pkg .package{padding:3px 10px 3px 3px;border-radius:8px;}"
".erm_pkg .chosen{background:#243e53;}"
".erm_pkg button.pick{background:transparent;border:none;padding:6px 9px;}"
".erm_pkg button.edge{padding:8px;}"
".erm_pkg button:hover{background:#2b4964;color:white;}"
".erm_pkg button:disabled{opacity:0.52;}"
".erm_pkg .muted,.erm_pkg .foot{color:#a9bcd1;font-size:13px;}"
".erm_pkg .pending{color:#ffd598;}"
".erm_pkg .ok{color:#81e7cb;}"
".erm_pkg .bad,.erm_pkg .missing{color:#ffa89d;}"
".erm_pkg .foot{padding:10px 22px;background:#151f2e;border-top:1px solid #293749;}"
>>.
