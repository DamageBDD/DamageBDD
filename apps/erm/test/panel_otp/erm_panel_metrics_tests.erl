-module(erm_panel_metrics_tests).
-include_lib("eunit/include/eunit.hrl").

with_root(Test) ->
    Name = lists:concat(["erm-metrics-", os:getpid(), "-", erlang:unique_integer([positive])]),
    Path = filename:join(os:getenv("TMPDIR", "/tmp"), Name),
    ok = file:make_dir(Path),
    try Test(Path)
    after ok = file:del_dir_r(Path) end.

write(Root, Name, Data) ->
    Path = filename:join(Root, Name),
    ok = filelib:ensure_dir(Path),
    ok = file:write_file(Path, [Data, <<"\n">>]).

sample(Root, Clock, State) ->
    erm_panel_metrics:sample(State, Root, Clock, fun() -> {undefined, undefined, undefined} end).

capacity_and_load_test() ->
    with_root(fun(Root) ->
        write(Root, "proc/stat", "cpu 10 0 20 70 0 0 0 0 0 0"),
        write(Root, "proc/meminfo", "MemTotal: 200 kB\nMemAvailable: 150 kB"),
        write(Root, "proc/loadavg", "0.10 0.50 1.00 3/1045 128"),
        write(Root, "proc/uptime", "300.55 401.11"),
        {A, S} = erm_panel_metrics:sample(erm_panel_metrics:new(), Root, -1000,
            fun() -> {50.0, 45, 100} end),
        ?assertEqual(undefined, maps:get(cpu, A)),
        write(Root, "proc/stat", "cpu 40 0 30 120 10 0 0 0 20 0\ncpu0 1 2 3 4"),
        {B, S2} = sample(Root, 0, S),
        ?assertMatch(#{cpu := 40.0, memory := 25.0, mem_total := 204800, mem_available := 153600,
                       uptime := 300.55, load := {0.1, 0.5, 1.0},
                       disk := 50.0, disk_free := 45, disk_total := 100}, B),
        {C, _} = sample(Root, 30000, S2),
        ?assertMatch(#{cpu := undefined, disk := undefined}, C)
    end).

interfaces_and_counter_reset_test() ->
    with_root(fun(Root) ->
        write(Root, "sys/class/net/eth0/device/id", "adapter"),
        write(Root, "sys/class/net/wlan0/device/id", "adapter"),
        write(Root, "sys/class/net/wlan0/operstate", "down"),
        Traffic = fun(Clock, N, S) ->
            Rows = [io_lib:format(" ~s: ~B 0 0 0 0 0 0 0 ~B 0 0 0 0 0 0 0~n", [Device, N, 3*N])
                || Device <- ["eth0", "wlan0", "lo", "tun0"]],
            write(Root, "proc/net/dev", Rows),
            sample(Root, Clock, S)
        end,
        {A, S} = Traffic(0, 30000, erm_panel_metrics:new()),
        ?assertMatch(#{interfaces := [<<"eth0">>], rx := undefined}, A),
        write(Root, "sys/class/net/wlan0/operstate", "up"),
        {B, S2} = Traffic(2000, 30050, S),
        ?assertMatch(#{interfaces := [<<"eth0">>, <<"wlan0">>], rx := 25.0, tx := 75.0}, B),
        {C, S3} = Traffic(3000, 40, S2),
        ?assertMatch(#{rx := undefined, tx := undefined}, C),
        {D, S4} = Traffic(4000, 40, S3),
        ?assertMatch(#{rx := +0.0, tx := +0.0}, D),
        {E, _} = Traffic(1000, 400, S4),
        ?assertMatch(#{rx := undefined, tx := undefined}, E)
    end).

whole_disk_counters_test() ->
    with_root(fun(Root) ->
        write(Root, "sys/block/nvme0n1/device/model", "test"),
        IO = fun(N) ->
            lists:foreach(fun(Device) ->
                write(Root, "sys/block/" ++ Device ++ "/stat",
                      io_lib:format("0 0 ~B 0 0 0 ~B 0 0 0 0", [N, N * 2]))
            end, ["nvme0n1", "nvme0n1/nvme0n1p1", "dm-0", "loop0"])
        end,
        IO(0),
        {A, S} = sample(Root, 0, erm_panel_metrics:new()),
        ?assertEqual(undefined, maps:get(read, A)),
        IO(10),
        {B, _} = sample(Root, 2000, S),
        ?assertMatch(#{read := 2560.0, write := 5120.0}, B)
    end).

sensors_and_hotplug_test() ->
    with_root(fun(Root) ->
        write(Root, "sys/class/hwmon/hwmon0/name", "nvme"),
        write(Root, "sys/class/hwmon/hwmon0/temp1_input", "81000"),
        write(Root, "sys/class/hwmon/hwmon1/name", "k10temp"),
        write(Root, "sys/class/hwmon/hwmon1/temp1_input", "70000"),
        write(Root, "sys/class/hwmon/hwmon1/temp2_label", "Tdie"),
        write(Root, "sys/class/hwmon/hwmon1/temp2_input", "43500"),
        write(Root, "sys/class/power_supply/AB/type", "Battery"),
        write(Root, "sys/class/power_supply/AB/scope", "Device"),
        write(Root, "sys/class/power_supply/AB/capacity", "99"),
        write(Root, "sys/class/power_supply/BAT0/type", "Battery"),
        write(Root, "sys/class/power_supply/BAT0/status", "Charging"),
        write(Root, "sys/class/power_supply/BAT0/capacity", "0"),
        {A, S} = sample(Root, 0, erm_panel_metrics:new()),
        ?assertMatch(#{temperature := 43.5, battery := +0.0, battery_status := <<"Charging">>}, A),
        write(Root, "sys/class/power_supply/BAT0/present", "0"),
        write(Root, "sys/class/hwmon/hwmon1/temp2_input", "999999"),
        write(Root, "sys/class/thermal/thermal_zone0/type", "cpu-thermal"),
        write(Root, "sys/class/thermal/thermal_zone0/temp", "34000"),
        {Cached, S2} = sample(Root, 4000, S),
        ?assertMatch(#{temperature := 43.5, battery := +0.0}, Cached),
        {B, _} = sample(Root, 5000, S2),
        ?assertMatch(#{temperature := 34.0, battery := undefined, battery_status := undefined}, B)
    end).

absent_and_malformed_test() ->
    with_root(fun(Root) ->
        {Absent, S} = sample(Root, 0, erm_panel_metrics:new()),
        ?assertEqual([], maps:get(interfaces, Absent)),
        ?assertEqual([undefined], lists:usort(maps:values(maps:remove(interfaces, Absent)))),
        write(Root, "proc/stat", "cpu 0 x 0 1"),
        write(Root, "proc/meminfo", "MemTotal: 0 kB\nMemAvailable: ?? kB"),
        write(Root, "proc/loadavg", "1 2 nan"),
        write(Root, "proc/uptime", "-1"),
        write(Root, "proc/net/dev", "eth0: oops"),
        {Broken, _} = sample(Root, 10000, S),
        ?assertEqual(Absent, Broken)
    end).
