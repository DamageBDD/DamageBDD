-module(damage_pkg_arch).
-export([scan/0, check/1, check/2, parse_desc/1, upgrades/2, valid_name/1, repository/1, read_plan/3]).

-ifndef(PACMAN).
-define(PACMAN, "/usr/bin/pacman").
-endif.

%% Read only the local DB. Refuse a mixed snapshot during package transactions.
scan() ->
    protect(fun() ->
        Root = dbpath(),
        unlocked(Root),
        Before = inventory(),
        Packages = maps:from_list([begin
            Path = filename:join([Root, "local", binary_to_list(<<N/binary, "-", V/binary>>), "desc"]),
            {ok, Data} = file:read_file(Path),
            #{name := N, version := V} = P = parse_desc(Data),
            {N, P}
        end || {N, V} <- maps:to_list(Before)]),
        Updates = upgrades(run(["-Qu"]), Before),
        Before = inventory(),
        unlocked(Root),
        {ok, Packages, Updates}
    end).

dbpath() -> application:get_env(damage_pkg, dbpath, "/var/lib/pacman").

unlocked(Root) ->
    case file:read_link_info(filename:join(Root, "db.lck")) of
        {error, enoent} -> ok;
        _ -> throw(database_locked)
    end.

inventory() ->
    {0, Data} = run(["-Q"]),
    Rows = [begin
        [N,V] = binary:split(Row, <<" ">>, [global]),
        true = valid_name(N),
        nomatch = binary:match(V, <<"/">>),
        true = V =/= <<>>,
        {N,V}
    end || Row <- lines(Data)],
    M = maps:from_list(Rows),
    true = map_size(M) > 0 andalso map_size(M) =:= length(Rows),
    M.

valid_name(N) when is_binary(N), byte_size(N) =< 255 ->
    re:run(N, <<"^[a-zA-Z0-9_+@][a-zA-Z0-9_+@.-]*$">>, [{capture, none}, dollar_endonly]) =:= match;
valid_name(_) -> false.

parse_desc(Data) ->
    Fields = maps:from_list([begin
        [Key | Values] = lines(Block),
        {Key, Values}
    end || Block <- binary:split(Data, <<"\n\n">>, [global]), Block =/= <<>>]),
    #{<<"%NAME%">> := [N], <<"%VERSION%">> := [V]} = Fields,
    #{name => N, version => V, depends => maps:get(<<"%DEPENDS%">>, Fields, []),
      provides => maps:get(<<"%PROVIDES%">>, Fields, [])}.

lines(Data) -> binary:split(Data, <<"\n">>, [global, trim_all]).

%% pacman -Qu exits 1 with no output when no updates match. stderr is merged
%% so missing databases and other diagnostics cannot masquerade as success.
upgrades({1, <<>>}, _) -> #{};
upgrades({0, Data}, Installed) when Data =/= <<>> ->
    maps:from_list([begin
        [Name, Old, <<"->">>, New | Flags] = binary:split(Line, <<" ">>, [global]),
        Old = maps:get(Name, Installed),
        true = New =/= <<>>,
        {Name, #{from => Old, to => New, flags => Flags}}
    end || Line <- lines(Data)]);
upgrades(_, _) -> throw(upgrade_query_failed).

%% Ensure that a live check refers to the installed versions in the UI.
%% The metadata snapshot may outlive an external pacman transaction.
check(Check, Packages) ->
    protect(fun() ->
        Versions = maps:map(fun(_, P) -> maps:get(version, P) end, Packages),
        ensure_current(Versions),
        Result = check(Check),
        ensure_current(Versions),
        Result
    end).

ensure_current(Versions) ->
    unlocked(dbpath()),
    case inventory() of
        Versions -> ok;
        _ -> throw(inventory_changed)
    end.

check(database) -> verify(["-Dk"]);
check({files, Name}) ->
    case valid_name(Name) of
        true -> verify(["-Qk", "--", binary_to_list(Name)]);
        false -> {error, invalid_package}
    end.

verify(Args) ->
    protect(fun() ->
        unlocked(dbpath()),
        case run(Args) of
            {0, _} -> unlocked(dbpath()), ok;
            {Code, _} -> {error, {pacman_check_failed, Code}}
        end
    end).

protect(F) ->
    try F() catch
        throw:Why -> {error, Why};
        error:enoent -> {error, pacman_missing};
        error:{badmatch, {error, Reason}} -> {error, Reason};
        error:_ -> {error, invalid_pacman_data}
    end.

%% Query plain database rows rather than treating user text as a pacman regex.
%% Keep the first match for duplicate names in repository priority order.
repository(Q) ->
    protect(fun() ->
        unlocked(dbpath()),
        {0, Data} = run(["-Sl"]),
        Rows = lists:foldl(fun(Line, Acc) ->
            [Repo, Name, Version | _] = binary:split(Line, <<" ">>, [global]),
            case not maps:is_key(Name, Acc) andalso valid_name(Name)
                andalso binary:match(string:lowercase(Name), Q) =/= nomatch of
                true -> Acc#{Name => #{repo => Repo, name => Name, version => Version}};
                false -> Acc
            end
        end, #{}, lines(Data)),
        Names = lists:sort(maps:keys(Rows)),
        Ordered = case maps:is_key(Q, Rows) of true -> [Q | lists:delete(Q, Names)]; false -> Names end,
        unlocked(dbpath()),
        {ok, #{results => [maps:get(N, Rows) || N <- lists:sublist(Ordered, 50)],
               truncated => map_size(Rows) > 50}}
    end).

run(Args) -> read_port(?PACMAN, ["--dbpath", dbpath(), "--color", "never" | Args]).

%% The only Python invocation exposed by the package service is a plan.
read_plan(Action, Name, Hash) ->
    Path = filename:join(code:priv_dir(damage_pkg), "erm-pkg"),
    filelib:is_regular(Path) orelse throw(planner_missing),
    read_port("/usr/bin/python3", ["-I", Path, "plan", atom_to_list(Action),
                                   binary_to_list(Name), binary_to_list(Hash), dbpath()]).

read_port(Program, Args) ->
    Port = open_port({spawn_executable, Program}, [
        binary, exit_status, use_stdio, stderr_to_stdout, hide,
        {env, [{"LC_ALL", "C"}]}, {args, Args}
    ]),
    try collect(Port, erlang:monotonic_time(millisecond) + 30000, [], 0)
    after
        try port_close(Port) catch error:badarg -> ok end
    end.

collect(_, _, _, Size) when Size > 8388608 -> throw(output_limit);
collect(Port, Deadline, Acc, Size) ->
    Left = Deadline - erlang:monotonic_time(millisecond),
    if Left =< 0 -> throw(timeout);
       true ->
        receive
            {Port, {data, B}} -> collect(Port, Deadline, [B | Acc], Size + byte_size(B));
            {Port, {exit_status, Code}} -> {Code, iolist_to_binary(lists:reverse(Acc))}
        after Left -> throw(timeout)
        end
    end.
