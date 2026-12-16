%%% Shared immutable world-clock data. All rows are derived from the same UNIX
%%% second. Never change the VM's TZ or spawn a process per city.
-module(erm_panel_clock).
-include_lib("kernel/include/file.hrl").
-export([load/0, load/1, local/1, pins/3, rows/3]).

-record(zone, {times = {}, ids = <<>>, types = {{0, <<"UTC">>}}, future = none}).
-opaque db() :: #{binary() => #zone{}}.
-export_type([db/0]).

-spec load() -> db().
load() -> load("/usr/share/zoneinfo").

-spec load(file:filename()) -> db().
load(Dir) ->
    scan(Dir, "", #{<<"UTC">> => #zone{}}).

%% Directory symlinks are not traversed. Include regular file aliases but
%% exclude duplicate POSIX / leap-second trees and host-specific pseudo-zones.
scan(Root, Subdir, Acc) ->
    case file:list_dir(filename:join(Root, Subdir)) of
        {ok, Names} ->
            lists:foldl(fun(Name, Zones) ->
                Id = case Subdir of "" -> Name; _ -> filename:join(Subdir, Name) end,
                case lists:member(Id, ["posix", "right", "localtime", "posixrules"]) of
                    true -> Zones;
                    false -> read_zone(Root, Id, Zones)
                end
            end, Acc, Names);
        _ -> Acc
    end.

read_zone(Root, Id, Zones) ->
    Path = filename:join(Root, Id),
    case file:read_link_info(Path) of
        {ok, #file_info{type = directory}} -> scan(Root, Id, Zones);
        _ ->
            case file:read_file_info(Path) of
                {ok, #file_info{type = regular, size = Size}} when Size >= 44, Size =< 65536 ->
                    try
                        true = printable(Id),
                        {ok, Bytes} = file:read_file(Path),
                        Zones#{list_to_binary(Id) => decode(Bytes)}
                    catch
                        error:_ -> Zones  % Metadata file, invalid zone or concurrent update.
                    end;
                _ -> Zones
            end
    end.

-spec local(integer()) -> map().
local(Seconds) ->
    {{_, Month, D} = Date, {Hour, Min, _}} = calendar:system_time_to_local_time(Seconds, second),
    Mon = element(Month, {"Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"}),
    #{date => iolist_to_binary([weekday(Date), ", ", two(D), " ", Mon]), time => hhmm(Hour, Min)}.

-spec pins(db(), integer(), [binary()]) -> [map()].
pins(Db, Seconds, Ids) ->
    [row(Id, maps:get(Id, Db), Seconds) || Id <- lists:uniq(Ids), maps:is_key(Id, Db)].

-spec rows(db(), integer(), binary()) -> [map()].
rows(Db, Seconds, Query) ->
    Needle = normalize(string:trim(Query)),
    [Row || Id <- lists:sort(maps:keys(Db)), Row <- [row(Id, maps:get(Id, Db), Seconds)],
            matches(Row, Needle)].

matches(_, <<>>) -> true;
matches(#{zone := Id, offset := Offset, abbr := Abbr}, Needle) ->
    binary:match(normalize(<<Id/binary, " ", Abbr/binary, " ", Offset/binary>>), Needle) /= nomatch.

normalize(Text) ->
    Lower = string:lowercase(binary:replace(Text, <<16#2212/utf8>>, <<"-">>, [global])),
    binary:replace(Lower, <<"_">>, <<" ">>, [global]).

row(Id, Zone, Seconds) ->
    {Offset, Abbr} = active(Zone, Seconds),
    {Date, {Hour, Min, _}} = calendar:system_time_to_universal_time(Seconds + Offset, second),
    Sign = case Offset < 0 of true -> $-; false -> $+ end,
    Shift = hhmm(abs(Offset) div 3600, abs(Offset) div 60 rem 60),
    #{zone => Id, city => binary:replace(filename:basename(Id), <<"_">>, <<" ">>, [global]),
      offset => <<"UTC", Sign, Shift/binary>>, abbr => Abbr, weekday => weekday(Date),
      time => hhmm(Hour, Min), day => Hour >= 6 andalso Hour < 18}.

weekday(Date) ->
    element(calendar:day_of_the_week(Date),
            {<<"Mon">>, <<"Tue">>, <<"Wed">>, <<"Thu">>, <<"Fri">>, <<"Sat">>, <<"Sun">>}).

hhmm(H, M) -> <<(two(H))/binary, $:, (two(M))/binary>>.
two(N) -> <<($0 + N div 10), ($0 + N rem 10)>>.

%% RFC 9636. For v2+ use the second data block (signed 64-bit transitions).
decode(<<"TZif", 0, _/binary>> = File) ->
    {Zone, <<>>} = block(File, 4),
    Zone;
decode(<<"TZif", V, _/binary>> = File) when V =:= $2; V =:= $3; V =:= $4 ->
    {_, <<"TZif", V, _/binary>> = Rest} = block(File, 4),
    {Zone, Tail} = block(Rest, 8),
    [<<>>, Rules, <<>>] = binary:split(Tail, <<"\n">>, [global]),
    Zone#zone{future = rules(Rules)}.

block(<<"TZif", _:16/binary, Utc:32, Std:32, Leap:32, Count:32, N:32, Len:32, Data/binary>>, W)
        when N >= 1, N =< 256, Len > 0, (Utc =:= 0 orelse Utc =:= N),
             (Std =:= 0 orelse Std =:= N) ->
    Width = W * 8,
    End = Leap * (W + 4) + Std + Utc,
    <<Ts:(Count*W)/binary, Ids:Count/binary, Types:(N*6)/binary, Names:Len/binary,
      _:End/binary, Rest/binary>> = Data,
    Instants = [T || <<T:Width/signed>> <= Ts],
    true = strictly_increasing(Instants),
    true = lists:all(fun(I) -> I < N end, binary_to_list(Ids)),
    Zones = [begin
                 true = Dst =< 1 andalso abs(Offset) =< 93600,
                 <<_:I/binary, S/binary>> = Names,
                 [Label, _] = binary:split(S, <<0>>),
                 true = printable(binary_to_list(Label)),
                 {Offset, Label}
             end || <<Offset:32/signed, Dst, I>> <= Types],
    {#zone{times = list_to_tuple(Instants), ids = Ids, types = list_to_tuple(Zones)}, Rest}.

printable(Bytes) -> lists:all(fun(C) -> C >= 32 andalso C =< 126 end, Bytes).

strictly_increasing([A, B | Rest]) -> A < B andalso strictly_increasing([B | Rest]);
strictly_increasing(_) -> true.

active(#zone{times = Ts, future = Rule}, T) when Rule =/= none,
        (tuple_size(Ts) =:= 0 orelse T > element(tuple_size(Ts), Ts)) ->
    recurring(Rule, T);
active(#zone{times = Ts, ids = Ids, types = Types}, T) ->
    case preceding(Ts, T, 0, tuple_size(Ts) + 1) of
        0 -> element(1, Types);
        I -> element(1 + binary:at(Ids, I - 1), Types)
    end.

preceding(_, _, L, H) when H - L =:= 1 -> L;
preceding(Ts, T, L, H) ->
    Mid = (L + H) div 2,
    case element(Mid, Ts) =< T of
        true -> preceding(Ts, T, Mid, H);
        false -> preceding(Ts, T, L, Mid)
    end.

%% Slim tzdata may rely on the POSIX footer even for the current year.
%% POSIX gives the offset to add to local time to obtain UTC, hence the minus.
rules(<<>>) -> none;
rules(S) when byte_size(S) =< 512 ->
    [Names | Dates] = binary:split(S, <<",">>, [global]),
    {Std, Rest} = designation(Names, undefined),
    case Dates of
        [] when Rest =:= <<>> -> {fixed, Std};
        [A, B] ->
            {Dst, <<>>} = designation(Rest, element(1, Std) + 3600),
            {Std, Dst, change(A), change(B)}
    end.

designation(S, Default) ->
    Pattern = "^([a-zA-Z]{3,}|<[a-zA-Z0-9+-]{3,}>)([+-]?[0-9]{1,2}(?::[0-5][0-9]){0,2})?(.*)$",
    {match, [Name, Delta, Rest]} = re:run(S, Pattern, [{capture, all_but_first, binary}]),
    Offset = case Delta of <<>> -> Default; _ -> -seconds(Delta) end,
    true = is_integer(Offset) andalso abs(Offset) =< 93600,
    {{Offset, string:trim(Name, both, "<>")}, Rest}.

seconds(<<$-, S/binary>>) -> -seconds(S);
seconds(<<$+, S/binary>>) -> seconds(S);
seconds(S) ->
    case [binary_to_integer(X) || X <- binary:split(S, <<":">>, [global])] of
        [H] -> H * 3600;
        [H, M] -> H * 3600 + M * 60;
        [H, M, Sec] -> H * 3600 + M * 60 + Sec
    end.

change(Rule) ->
    {Day, At} = case binary:split(Rule, <<"/">>) of
        [Date] -> {Date, 7200};
        [Date, Time] -> {Date, seconds(Time)}
    end,
    true = abs(At) < 168 * 3600,
    {day_rule(Day), At}.

day_rule(<<$M, S/binary>>) ->
    [M, W, D] = [binary_to_integer(X) || X <- binary:split(S, <<".">>, [global])],
    true = M >= 1 andalso M =< 12 andalso W >= 1 andalso W =< 5 andalso D >= 0 andalso D =< 6,
    {M, W, D};
day_rule(<<$J, N/binary>>) ->
    I = binary_to_integer(N),
    true = I >= 1 andalso I =< 365,
    {julian, I};
day_rule(N) ->
    I = binary_to_integer(N),
    true = I >= 0 andalso I =< 365,
    {ordinal, I}.

recurring({fixed, Zone}, _) -> Zone;
recurring({{StdOffset, _} = Std, {DstOffset, _} = Dst, A, B}, T) ->
    {{Year, _, _}, _} = calendar:system_time_to_universal_time(T + StdOffset, second),
    Start = boundary(Year, A, StdOffset),
    Stop = boundary(Year, B, DstOffset),
    case Start < Stop of
        true when T >= Start, T < Stop -> Dst;
        false when T >= Start; T < Stop -> Dst;  % Across New Year.
        _ -> Std
    end.

boundary(Y, {Rule, At}, Before) ->
    (day_number(Y, Rule) - calendar:date_to_gregorian_days(1970, 1, 1)) * 86400 + At - Before.

day_number(Y, {M, W, D}) ->
    First = calendar:day_of_the_week(Y, M, 1) rem 7,
    N = 1 + (D + 7 - First) rem 7 + (W - 1) * 7,
    %% Week 5 means the final occurrence, even in a four-week month.
    Last = calendar:last_day_of_the_month(Y, M),
    calendar:date_to_gregorian_days(Y, M, if N > Last -> N - 7; true -> N end);
day_number(Y, {julian, I}) ->
    Leap = case I >= 60 andalso calendar:is_leap_year(Y) of true -> 1; false -> 0 end,
    day_number(Y, {ordinal, I - 1 + Leap});
day_number(Y, {ordinal, I}) ->
    calendar:date_to_gregorian_days(Y, 1, 1) + I.
