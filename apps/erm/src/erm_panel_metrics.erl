%% Linux telemetry for the desktop shell. Keep one sampler per X display, on
%% a worker outside the render/event loop. Gaps must not look like zero load.
-module(erm_panel_metrics).

-export([new/0, sample/1]).
-ifdef(TEST).
-export([sample/4]).
-endif.

%% cpu, memory, disk and battery are percentages. Rates are bytes/second,
%% capacities are bytes, temperature is Celsius and uptime is in seconds.
%% load contains the 1, 5 and 15 minute averages. Missing values are undefined.
-spec new() -> map().
new() -> #{}.

-spec sample(map()) -> {map(), map()}.
sample(State) ->
    sample(State, "/", erlang:monotonic_time(millisecond), fun root_capacity/0).

sample(State, Root, Now, Capacity) ->
    Elapsed = Now - maps:get(time, State, Now),
    Ticks = ticks(read(Root, "proc/stat")),
    Net = network(Root),
    Blocks = blocks(Root),
    {Rx, Tx} = rates(Net, maps:get(net, State, #{}), Elapsed),
    {Read, Write} = rates(Blocks, maps:get(blocks, State, #{}), Elapsed),
    {Memory, Available, Total} = memory(read(Root, "proc/meminfo")),
    {_, {Temp, Charge, Status}} = Sensors =
        cached(maps:get(sensors, State, undefined), Now, 5000, fun() -> sensors(Root) end),
    {_, {Disk, DiskFree, DiskTotal}} = Filesystem =
        cached(maps:get(disk, State, undefined), Now, 30000, Capacity),
    Snapshot = #{
        cpu => utilization(Ticks, maps:get(ticks, State, undefined), Elapsed),
        memory => Memory, mem_available => Available, mem_total => Total,
        disk => Disk, disk_free => DiskFree, disk_total => DiskTotal,
        rx => Rx, tx => Tx, interfaces => lists:sort(maps:keys(Net)),
        read => Read, write => Write, temperature => Temp,
        battery => Charge, battery_status => Status,
        uptime => first(read(Root, "proc/uptime")),
        load => load(read(Root, "proc/loadavg"))
    },
    {Snapshot, #{time => Now, ticks => Ticks, net => Net, blocks => Blocks,
                 sensors => Sensors, disk => Filesystem}}.

cached({Then, _} = Cache, Now, Interval, _) when Now >= Then, Now - Then < Interval -> Cache;
cached(_, Now, _, Sample) -> {Now, Sample()}.

read(Dir, Name) ->
    case file:read_file(filename:join(Dir, Name)) of
        {ok, Bytes} -> Bytes;
        _ -> <<>>
    end.

dirs(Root, Name) ->
    Path = filename:join(Root, Name),
    case file:list_dir(Path) of
        {ok, Names} -> [filename:join(Path, N) || N <- lists:sort(Names)];
        _ -> []
    end.

line(Bin) -> hd(binary:split(Bin, <<"\n">>)).
lines(Bin) -> binary:split(Bin, <<"\n">>, [global, trim_all]).
fields(Bin) -> binary:split(Bin, [<<" ">>, <<"\t">>, <<"\n">>], [global, trim_all]).

uint(Bin) when byte_size(Bin) =< 20 ->
    try binary_to_integer(Bin) of
        N when N >= 0 -> N;
        _ -> undefined
    catch error:badarg -> undefined end;
uint(_) -> undefined.

number(Bin) when byte_size(Bin) =< 32 ->
    try binary_to_float(Bin) of
        N when N >= 0 -> N;
        _ -> undefined
    catch error:badarg -> uint(Bin) end;
number(_) -> undefined.

first(Bin) ->
    case fields(Bin) of
        [Value | _] -> number(Value);
        [] -> undefined
    end.

load(Bin) ->
    case [number(V) || V <- lists:sublist(fields(Bin), 3)] of
        [A, B, C] when is_number(A), is_number(B), is_number(C) -> {A, B, C};
        _ -> undefined
    end.

%% user + nice already include guest time. Idle includes I/O wait.
ticks(Bin) ->
    case fields(line(Bin)) of
        [<<"cpu">> | Values] when length(Values) >= 4 ->
            Ns = [uint(V) || V <- lists:sublist(Values, 8)],
            case lists:all(fun is_integer/1, Ns) of
                true -> {lists:sum(Ns), lists:sum(lists:sublist(Ns, 4, 2))};
                false -> undefined
            end;
        _ -> undefined
    end.

utilization({T, I}, {T0, I0}, Ms) when Ms > 0, T > T0, I >= I0, I - I0 =< T - T0 ->
    100 * ((T - T0) - (I - I0)) / (T - T0);
utilization(_, _, _) -> undefined.

memory(Bin) ->
    Vals = maps:from_list([{K, uint(V)} || Row <- lines(Bin),
        [K, V, <<"kB">>] <- [fields(Row)], K == <<"MemTotal:">> orelse K == <<"MemAvailable:">>]),
    case Vals of
        #{<<"MemTotal:">> := T, <<"MemAvailable:">> := A}
          when is_integer(T), is_integer(A), T > 0, A =< T ->
            {100 * (T - A) / T, A * 1024, T * 1024};
        _ -> {undefined, undefined, undefined}
    end.

network(Root) ->
    Links = [{Name, {Rx, Tx}} || Row <- lines(read(Root, "proc/net/dev")),
        [Label, Counters] <- [binary:split(Row, <<":">>)],
        [Name] <- [fields(Label)], Name =/= <<"lo">>,
        binary:match(Name, <<"/">>) =:= nomatch,
        [R, _, _, _, _, _, _, _, T | _] <- [fields(Counters)],
        Rx <- [uint(R)], Tx <- [uint(T)], is_integer(Rx), is_integer(Tx)],
    Devices = [{Name, Pair, filename:join([Root, "sys/class/net", Name])} || {Name, Pair} <- Links],
    Live = [{N, P, D} || {N, P, D} <- Devices,
            lists:member(line(read(D, "operstate")), [<<"up">>, <<"unknown">>, <<>>])],
    %% When a VPN or bridge wraps a physical link, count traffic only once.
    case [{N, P} || {N, P, D} <- Live, filelib:is_dir(filename:join(D, "device"))] of
        [] -> maps:from_list([{N, P} || {N, P, _} <- Live]);
        Physical -> maps:from_list(Physical)
    end.

blocks(Root) ->
    %% Linux reports I/O in 512-byte sectors. Skip partitions and stacked
    %% devices, whose activity already appears in the underlying disk totals.
    maps:from_list([{filename:basename(Dir), {Read * 512, Write * 512}}
        || Dir <- dirs(Root, "sys/block"), filelib:is_dir(filename:join(Dir, "device")),
           [_, _, R, _, _, _, W | _] <- [fields(read(Dir, "stat"))],
           Read <- [uint(R)], Write <- [uint(W)], is_integer(Read), is_integer(Write)]).

rates(Current, Previous, Ms) when Ms > 0 ->
    %% Take differences before aggregating, so hotplug and counter resets
    %% never become traffic spikes.
    Deltas = [{A - X, B - Y} || {Id, {A, B}} <- maps:to_list(Current),
        {X, Y} <- [maps:get(Id, Previous, undefined)], A >= X, B >= Y],
    case Deltas of
        [] -> {undefined, undefined};
        _ ->
            {Left, Right} = lists:unzip(Deltas),
            {1000 * lists:sum(Left) / Ms, 1000 * lists:sum(Right) / Ms}
    end;
rates(_, _, _) -> {undefined, undefined}.

sensors(Root) ->
    Hwmon = [cpu_sensor(D) || D <- dirs(Root, "sys/class/hwmon")],
    Thermal = [first(read(D, "temp")) || D <- dirs(Root, "sys/class/thermal"),
                cpu_zone(line(read(D, "type")))],
    Temp = case [N / 1000 || N <- Hwmon ++ Thermal, is_number(N), N > 0, N =< 130000] of
        [] -> undefined;
        Values -> lists:max(Values)
    end,
    {Charge, Status} = battery(dirs(Root, "sys/class/power_supply")),
    {Temp, Charge, Status}.

cpu_zone(<<"cpu", _/binary>>) -> true;
cpu_zone(<<"CPU", _/binary>>) -> true;
cpu_zone(<<"x86_pkg_temp", _/binary>>) -> true;
cpu_zone(_) -> false.

cpu_sensor(Dir) ->
    case line(read(Dir, "name")) of
        <<"k10temp">> ->
            %% Tdie is the measured die temperature. Tctl can include an offset.
            case line(read(Dir, "temp2_label")) of
                <<"Tdie">> -> first(read(Dir, "temp2_input"));
                _ -> first(read(Dir, "temp1_input"))
            end;
        Driver when Driver == <<"coretemp">>; Driver == <<"zenpower">>; Driver == <<"cpu_thermal">> ->
            first(read(Dir, "temp1_input"));
        _ -> undefined
    end.

battery([]) -> {undefined, undefined};
battery([Dir | Rest]) ->
    case line(read(Dir, "type")) == <<"Battery">> andalso
         line(read(Dir, "scope")) =/= <<"Device">> andalso
         line(read(Dir, "present")) =/= <<"0">> andalso first(read(Dir, "capacity")) of
        Charge when is_number(Charge), Charge =< 100 ->
            Status = case line(read(Dir, "status")) of <<>> -> undefined; S -> S end,
            {float(Charge), Status};
        _ -> battery(Rest)
    end.

%% OTP has no statvfs call. Query only / with a fixed executable and argv.
%% The panel stays functional when coreutils is unavailable.
root_capacity() ->
    Unknown = {undefined, undefined, undefined},
    try
        Port = open_port({spawn_executable, "/usr/bin/df"},
            [binary, exit_status, use_stdio, stderr_to_stdout,
             {args, ["-B1", "--output=size,used,avail", "/"]}, {env, [{"LC_ALL", "C"}]}]),
        %% A sampler running in an OTP server may trap exits. Leave its
        %% supervision mailbox free of signals from the short-lived probe.
        unlink(Port),
        receive {'EXIT', Port, _} -> ok after 0 -> ok end,
        try
            [_, Row] = lines(collect(Port, erlang:monotonic_time(millisecond) + 500, <<>>)),
            [T, U, A] = [binary_to_integer(V) || V <- fields(Row)],
            true = T > 0 andalso U >= 0 andalso A >= 0 andalso U + A > 0,
            {100 * U / (U + A), A, T}
        after
            try erlang:port_close(Port) catch error:badarg -> ok end
        end
    catch error:_ -> Unknown end.

collect(Port, Deadline, Acc) ->
    Wait = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, Data}} when byte_size(Acc) + byte_size(Data) =< 4096 ->
            collect(Port, Deadline, <<Acc/binary, Data/binary>>);
        {Port, {exit_status, 0}} -> Acc;
        {Port, _} -> <<>>
    after Wait -> <<>>
    end.
