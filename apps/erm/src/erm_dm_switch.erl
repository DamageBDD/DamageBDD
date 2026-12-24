%%% Fast user switching on the two native greetd VTs. Run in the caller's
%%% logind scope: a stale systemd-user/tmux environment cannot select a seat.
-module(erm_dm_switch).
-include_lib("kernel/include/file.hrl").
-export([targets/0, switch/0, switch/1, greeter_action/1, cli/1]).

-define(UNIT, "erm-greetd-switch.service").

targets() ->
    checked(fun() ->
        {Source, Peers} = desktop_seat(),
        {ok, [{id(P), prop(P, "Name")} || P <- Peers, parked(Source, P)]}
    end).

switch() -> switch(any).
switch(Request) ->
    checked(fun() ->
        require(Request =:= any orelse valid_id(Request), invalid_target),
        {Source, Peers} = desktop_seat(),
        Target = choose(Source, Peers, Request),
        check_display(Source),
        require(lock_helper([binary_to_list(id(Source))], 18000), lock_unavailable),
        %% The menu and PAM lock prompt can outlive a session. Re-read both
        %% endpoints including the source LockedHint before committing.
        {Current, Now} = desktop_seat(),
        require(id(Current) =:= id(Source) andalso vt(Current) =:= vt(Source)
                andalso locked(Current), lock_unconfirmed),
        require(choose(Current, Now, Request) =:= Target, target_changed),
        activate(Target)
    end).

greeter_action(User) when is_binary(User) ->
    %% Administrators can keep a custom primary VT or greeter account. Fresh
    %% PAM logins there still pass through the session owner's per-UID guard.
    case checked(fun() -> greeter_login(User) end) of
        {error, outside_erm_seat} -> new_login;
        Result -> Result
    end.

greeter_login(User) ->
    case companion_active() of
        false -> new_login;
        true ->
            {Greeter, Peers} = greeter_seat(),
            case [P || P <- Peers, prop(P, "Name") =:= User,
                       (desktop(P) orelse graphical(P))] of
                [] -> new_login;
                [P] ->
                    require(parked(Greeter, P), desktop_already_open),
                    activate({session, id(P)}),
                    resumed;
                _ -> fail(desktop_already_open)
            end
    end.

%% A session can disappear between show-seat and show-session. Retry the
%% entire snapshot once, so a failed lookup alone never authorizes login.
greeter_seat() ->
    try read_seat(greeter)
    catch throw:{switch_error, logind_unavailable} -> read_seat(greeter)
    end.

%% logind keeps closing scopes around while remaining children drain.
%% A missing locker proof alone never means an online desktop has ended.
ended(P) ->
    prop(P, "Active") =:= <<"no">> andalso prop(P, "State") =:= <<"closing">>.

desktop_seat() ->
    require(companion_active(), switching_unavailable),
    read_seat(user).

companion_active() ->
    case erm_dm_ops:run("systemctl", ["is-active", "--quiet", ?UNIT], 2000) of
        {ok, _} -> true;
        {error, {exit_status, N, _}} when N =:= 3; N =:= 4 -> false;
        _ -> fail(logind_unavailable)
    end.

read_seat(Role) ->
    Self = session("self"),
    require(owned(Self) andalso native(Self) andalso active(Self)
            andalso role(Self) =:= Role, outside_erm_seat),
    Ids = string:lexemes(command("loginctl", ["show-seat", "seat0", "--property=Sessions", "--value"],
                                 logind_unavailable), " \n\t"),
    SelfId = id(Self),
    require(lists:member(SelfId, Ids) andalso lists:all(fun valid_id/1, Ids), logind_unavailable),
    Others = [session(binary_to_list(I)) || I <- Ids, I =/= SelfId],
    %% A closing scope may already have lost its VT. Keep the stricter
    %% occupancy checks for switches, which can activate a VT without PAM.
    Peers = [P || P <- Others, Role =/= greeter orelse not ended(P)],
    require(lists:all(fun(P) -> prop(P, "Seat") =:= <<"seat0">> andalso vt(P) =/= <<>> end,
                      Peers), logind_unavailable),
    {Self, Peers}.

session(Which) ->
    Keys = ["Id", "User", "Name", "Seat", "VTNr", "Remote", "Active", "State",
            "Class", "Type", "Service", "LockedHint"],
    Args = ["show-session", Which | ["--property=" ++ K || K <- Keys]],
    Text = command("loginctl", Args, logind_unavailable),
    P = maps:from_list([{K, V} || Line <- binary:split(Text, <<"\n">>, [global]),
                                   [K, V] <- [binary:split(Line, <<"=">>)] ]),
    require(valid_id(id(P)) andalso (Which =:= "self" orelse list_to_binary(Which) =:= id(P)),
            logind_unavailable),
    P.

owned(P) ->
    case file:read_file_info("/proc/self") of
        {ok, #file_info{uid = Uid}} -> prop(P, "User") =:= integer_to_binary(Uid);
        _ -> false
    end.

native(P) ->
    (vt(P) =:= <<"1">> orelse vt(P) =:= <<"8">>) andalso
    prop(P, "Seat") =:= <<"seat0">> andalso prop(P, "Remote") =:= <<"no">>.

active(P) -> prop(P, "Active") =:= <<"yes">> andalso prop(P, "State") =:= <<"active">>.

role(P) ->
    case {prop(P, "Name"), vt(P)} of
        {<<"erm-greeter">>, <<"1">>} -> greeter_role(P);
        {<<"erm-greeter-alt">>, <<"8">>} -> greeter_role(P);
        _ -> case desktop(P) of true -> user; false -> unknown end
    end.

greeter_role(P) ->
    case {prop(P, "Class"), prop(P, "Service")} of
        {C, S} when (C =:= <<"greeter">> orelse C =:= <<"user">>),
                    (S =:= <<"greetd">> orelse S =:= <<"greetd-greeter">>) -> greeter;
        _ -> unknown
    end.

desktop(P) ->
    C = prop(P, "Class"),
    native(P) andalso (C =:= <<"user">> orelse C =:= <<"user-early">>) andalso
    prop(P, "Service") =:= <<"greetd">> andalso
    (prop(P, "Type") =:= <<"tty">> orelse prop(P, "Type") =:= <<"x11">>).

graphical(P) -> lists:member(prop(P, "Type"), [<<"x11">>, <<"wayland">>]).

parked(Source, P) ->
    vt(P) =:= other_vt(Source) andalso role(P) =:= user andalso
    prop(P, "User") =/= prop(Source, "User") andalso prop(P, "User") =/= <<>> andalso
    prop(P, "State") =:= <<"online">> andalso prop(P, "Active") =:= <<"no">> andalso
    locked(P).

locked(P) ->
    prop(P, "LockedHint") =:= <<"yes">> andalso
    lock_helper(["--check", binary_to_list(prop(P, "User")), binary_to_list(id(P))], 1500).

choose(Source, Peers, Request) ->
    VT = other_vt(Source),
    case [P || P <- Peers, vt(P) =:= VT] of
        [] when Request =:= any, VT =:= <<"8">> ->
            %% greetd switch=false waits for tty8 before creating its greeter.
            {vacant, VT};
        [P] ->
            IsGreeter = native(P) andalso role(P) =:= greeter andalso
                        prop(P, "State") =:= <<"online">> andalso prop(P, "Active") =:= <<"no">>,
            Allowed = (IsGreeter andalso Request =:= any) orelse parked(Source, P),
            require(Allowed andalso (Request =:= any orelse Request =:= id(P)), target_unavailable),
            {session, id(P)};
        _ -> fail(target_unavailable)
    end.

other_vt(P) -> case vt(P) of <<"1">> -> <<"8">>; <<"8">> -> <<"1">> end.
prop(P, K) -> maps:get(list_to_binary(K), P, <<>>).
id(P) -> prop(P, "Id").
vt(P) -> prop(P, "VTNr").

valid_id(B) when is_binary(B), byte_size(B) > 0, byte_size(B) =< 64,
                 B =/= <<"self">>, B =/= <<"auto">> ->
    re:run(B, <<"^[a-zA-Z0-9_][a-zA-Z0-9_-]*$">>, [{capture, none}, dollar_endonly]) =:= match;
valid_id(_) -> false.

check_display(P) ->
    case {os:getenv("DISPLAY"), os:getenv("XAUTHORITY")} of
        {[$: | _], XA} when is_list(XA), XA =/= [] -> ok;
        _ -> fail(wrong_display)
    end,
    %% Prove that the X connection i3lock will use belongs to this VT.
    Expected = <<"XFree86_VT(INTEGER) = ", (vt(P))/binary>>,
    require(command("xprop", ["-root", "XFree86_VT"], wrong_display) =:= Expected, wrong_display).

lock_helper(Args, Timeout) ->
    case code:priv_dir(erm) of
        {error, _} -> false;
        Priv ->
            Helper = filename:join([Priv, "herbstluftwm", "bin", "erm-switch-lock"]),
            case erm_dm_ops:run(Helper, Args, Timeout) of
                {ok, _} -> true;
                _ -> false
            end
    end.

activate({vacant, VT}) ->
    bus("/org/freedesktop/login1/seat/seat0", "Seat", ["SwitchTo", "u", binary_to_list(VT)]);
activate({session, Id}) ->
    bus("/org/freedesktop/login1", "Manager", ["ActivateSessionOnSeat", "ss", binary_to_list(Id), "seat0"]).

bus(Path, Interface, Args) ->
    _ = command("busctl", ["--system", "--allow-interactive-authorization=no", "call",
        "org.freedesktop.login1", Path, "org.freedesktop.login1." ++ Interface | Args], activation_failed),
    ok.

command(Name, Args, Error) ->
    case erm_dm_ops:run(Name, Args, 2000) of
        {ok, Bin} when byte_size(Bin) < 4096 -> Bin;
        _ -> fail(Error)
    end.

checked(Fun) ->
    try Fun() catch throw:{switch_error, Reason} -> {error, Reason} end.
require(true, _) -> ok;
require(false, Reason) -> fail(Reason).
fail(Reason) -> throw({switch_error, Reason}).

cli(["switch-targets"]) ->
    case targets() of
        {ok, Entries} ->
            [io:format("~s\t~s~n", [Id, Name]) || {Id, Name} <- Entries,
              re:run(Name, <<"^[A-Za-z0-9_][A-Za-z0-9_@.-]{0,63}\\$?$">>,
                     [{capture, none}, dollar_endonly]) =:= match],
            halt(0);
        Error -> finish(Error)
    end;
cli(["switch-user"]) -> finish(switch());
cli(["switch-user", Id]) -> finish(switch(list_to_binary(Id))).

finish(ok) -> halt(0);
finish({error, Error}) ->
    Text = case Error of
        switching_unavailable -> "Fast switching requires the ERM login manager and its companion greetd service.";
        outside_erm_seat -> "Open the exit menu from an active ERM login on seat0.";
        wrong_display -> "Could not verify the current X display and VT for locking.";
        lock_unavailable -> "Could not lock this desktop. Check that i3lock, busctl and the ERM lock helper are installed.";
        lock_unconfirmed -> "The desktop lock could not be confirmed.";
        activation_failed -> "logind declined the switch. Unlock this desktop to continue.";
        target_unavailable -> "The other desktop is unavailable or unlocked. Reopen the menu to refresh.";
        target_changed -> "The other session changed. Reopen the menu to refresh.";
        invalid_target -> "Invalid session identifier.";
        logind_unavailable -> "Could not inspect local logins through systemd-logind."
    end,
    io:format(standard_error, "~s~n", [Text]),
    halt(1).
