%% One local snapshot per program. A failed read never initializes a blank log.
-module(erm_gym_store).
-include_lib("kernel/include/file.hrl").
-export([open/1, save/2, export/1]).

-define(MAX_BYTES, 16777216).

open(Program) when is_binary(Program), byte_size(Program) > 0 ->
    try
        Dir = state_dir(),
        ok = ensure_dir(Dir),
        Key = crypto:hash(sha256, Program),
        Path = filename:join(Dir, binary_to_list(binary:encode_hex(Key, lowercase)) ++ ".term"),
        {Revision, Model} = case snapshot(Path) of
            missing -> {0, #{active => undefined, history => [], selection => {1,1}, mode => solo}};
            {Rev, Data} ->
                %% On a cold VM, intern schema atoms through the owning code.
                %% Never turn arbitrary names from the state file into atoms.
                _ = code:ensure_loaded(erm_gym_program),
                _ = code:ensure_loaded(erm_gym_session),
                _ = code:ensure_loaded(erm_gym_planner),
                _ = code:ensure_loaded(erm_gym_editor),
                %% Restrict to an uncompressed ETF tuple and consume all bytes.
                <<131, 104, 3, _/binary>> = Data,
                N = byte_size(Data),
                {{erm_gym_v1, Key, M}, N} = binary_to_term(Data, [safe, used]),
                true = valid(M),
                {Rev, M}
        end,
        Cursor = atomics:new(1, [{signed, false}]),
        atomics:put(Cursor, 1, Revision),
        {ok, #{path => Path, key => Key, cursor => Cursor}, Model}
    catch _:_ -> {error, gym_state_unavailable} end;
open(_) -> {error, invalid_program_id}.

state_dir() ->
    case os:getenv("ERM_GYM_STATE_DIR") of
        [$/|_] = Override -> Override;
        Empty when Empty =:= false; Empty =:= "" ->
            Root = case os:getenv("XDG_STATE_HOME") of
                [$/|_] = Xdg -> Xdg;
                _ -> filename:join([os:getenv("HOME"), ".local", "state"])
            end,
            filename:join([Root, "erm", "gym"])
    end.

%% Never chmod a pre-existing directory such as the legacy Org export folder.
ensure_dir(Dir) ->
    absolute = filename:pathtype(Dir),
    ok = filelib:ensure_dir(Dir),
    case file:make_dir(Dir) of
        ok -> ok = file:change_mode(Dir, 8#700);
        {error, eexist} -> ok
    end,
    {ok, #file_info{uid = Owner}} = file:read_file_info("/proc/self"),
    {ok, #file_info{type = directory, uid = Owner, mode = Mode}} = file:read_link_info(Dir),
    0 = Mode band 8#022,
    ok.

snapshot(Path) ->
    case file:read_link_info(Path) of
        {error, enoent} -> missing;
        {ok, #file_info{type = regular, mode = Mode, size = Size, links = 1}}
          when Size =< ?MAX_BYTES, Mode band 8#077 =:= 0 ->
            {ok, F} = file:open(Path, [raw, binary, read]),
            try
                {ok, Bin = <<Hash:32/binary, Data/binary>>} = file:read(F, Size + 1),
                Size = byte_size(Bin),
                Hash = crypto:hash(sha256, Data),
                {revision(Hash), Data}
            after file:close(F) end
    end.

%% A desktop has one writer. Detect stale handles, missing files and external
%% edits before publishing again. Zero denotes an as-yet unwritten snapshot.
revision(<<Rev:63, _/bitstring>>) -> Rev + 1.

save(#{path := Path, key := Key, cursor := Cursor}, Model) ->
    try
        true = valid(Model),
        Data = term_to_binary({erm_gym_v1, Key, Model}),
        true = byte_size(Data) + 32 =< ?MAX_BYTES,
        Hash = crypto:hash(sha256, Data),
        Expected = atomics:get(Cursor, 1),
        ok = publish(Path, [Hash, Data], fun(Temp) ->
            case snapshot(Path) of
                missing when Expected =:= 0 -> file:make_link(Temp, Path);
                {Expected, _} -> file:rename(Temp, Path);
                _ -> throw(changed)
            end
        end),
        atomics:put(Cursor, 1, revision(Hash)),
        ok
    catch
        throw:changed -> {error, gym_state_changed};
        _:_ -> {error, gym_write_failed}
    end.

valid(#{active := A, history := H, selection := {C,W}, mode := Mode} = M) ->
    (A =:= undefined orelse is_map(A)) andalso
    is_list(H) andalso lists:all(fun is_map/1, H) andalso
    is_integer(C) andalso C > 0 andalso is_integer(W) andalso W > 0 andalso
    (Mode =:= solo orelse Mode =:= coach) andalso plain(M, 0);
valid(_) -> false.

%% The session module checks the domain schema. Refuse runtime objects even
%% if their atoms already exist in this VM.
plain(_, D) when D > 16 -> false;
plain(M, D) when is_map(M) ->
    maps:fold(fun(K,V,Ok) -> Ok andalso plain(K,D+1) andalso plain(V,D+1) end, true, M);
plain(L, D) when is_list(L) -> lists:all(fun(V) -> plain(V,D+1) end, L);
plain(T, D) when is_tuple(T) -> plain(tuple_to_list(T), D);
plain(V, _) -> is_binary(V) orelse is_atom(V) orelse is_number(V).

publish(Path, Bytes, Commit) ->
    Temp = Path ++ "." ++ nonce() ++ ".tmp",
    {ok, F} = file:open(Temp, [raw, binary, write, exclusive]),
    try
        ok = file:change_mode(Temp, 8#600),
        ok = file:write(F, Bytes),
        ok = file:sync(F),
        ok = file:close(F),
        ok = Commit(Temp)
    after
        _ = file:close(F),
        _ = file:delete(Temp)
    end.

nonce() -> binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8), lowercase)).

%% Export is opt-in. Keep the original wx grid's files untouched.
export(#{finished := Finished, started := Started, exercises := [_|_] = Exercises} = S)
  when is_integer(Finished), is_integer(Started) ->
    try
        Dir = filename:join([os:getenv("HOME"), "Org", "workouts"]),
        ok = ensure_dir(Dir),
        {{Y,M,D},{H,Min,Sec}} = calendar:system_time_to_local_time(Started, second),
        Prefix = io_lib:format("~4..0B-~2..0B-~2..0B_~2..0B~2..0B~2..0B_gym_",
                               [Y,M,D,H,Min,Sec]),
        Base = filename:join(Dir, lists:flatten(Prefix) ++ nonce()),
        Rows = lists:append([movement(I, E) || {I,E} <- lists:enumerate(Exercises)]),
        Csv = Base ++ ".csv",
        ok = create(Csv, csv(S, Rows)),
        try ok = create(Base ++ ".org", org(S, Rows))
        catch _:_ -> file:delete(Csv), throw(org_failed) end,
        {ok, unicode:characters_to_binary(Dir)}
    catch _:_ -> {error, gym_export_failed} end;
export(_) -> {error, unfinished_session}.

create(Path, Bytes) -> publish(Path, Bytes, fun(Temp) -> file:make_link(Temp, Path) end).

movement(I, #{logs := Logs, status := Status} = E) ->
    Sets = case Logs of [] -> [{<<>>, #{}}]; _ -> lists:enumerate(Logs) end,
    [[I, maps:get(name,E),
      maps:get(sets,E), maps:get(reps,E), maps:get(load,E), maps:get(rpe,E),
      Status, J, maps:get(reps,L,<<>>), maps:get(load,L,<<>>),
      maps:get(rpe,L,<<>>), maps:get(note,L,<<>>), maps:get(warning,E,<<>>),
      maps:get(cue,E,<<>>)]
     || {J,L} <- Sets].

columns() ->
    [row, exercise, plan_sets, plan_reps, plan_load, plan_rpe,
     status, set, actual_reps, actual_load, actual_rpe, set_note, warning, plan_cue].

timestamp(T) ->
    list_to_binary(calendar:system_time_to_rfc3339(T, [{unit,second}, {offset,"Z"}])).

csv(S, Rows) ->
    Header = [session_id, started_utc, finished_utc, elapsed_seconds, mode, coach,
              cycle, week, variant, day, session_note],
    Session = [maps:get(id,S), timestamp(maps:get(started,S)), timestamp(maps:get(finished,S)),
               maps:get(elapsed,S), maps:get(mode,S), maps:get(coach,S), maps:get(cycle,S),
               maps:get(week,S), maps:get(variant,S,<<>>), maps:get(day,S), maps:get(note,S)],
    %% Keep legacy fields in their original order for existing readers.
    Info = maps:get(plan_info,S,#{}),
    Plan = [maps:get(title,S,<<>>),maps:get(day_note,S,<<>>),maps:get(revision,Info,<<>>),
            maps:get(mode,Info,<<>>),maps:get(coach,Info,<<>>)],
    [csv_row(Header ++ columns() ++ [day_title,day_note,plan_revision,plan_mode,plan_coach]),
     [csv_row(Session ++ R ++ Plan) || R <- Rows]].

csv_row(R) -> [lists:join($,, [csv_cell(text(X)) || X <- R]), "\r\n"].

%% Quoting alone does not prevent spreadsheet applications evaluating formulas.
csv_cell(B) ->
    Prefix = case re:run(B, <<"^[\\s\\p{Z}\\x{FEFF}]*[=+@＝＋＠－-]"/utf8>>,
                         [unicode, {capture,none}]) of
        match -> $';
        nomatch -> []
    end,
    [$", Prefix, binary:replace(B, <<"\"">>, <<"\"\"">>, [global]), $"].

org(S, Rows) ->
    Info = maps:get(plan_info,S,#{}),
    ["* Week ", integer_to_binary(maps:get(week,S)), " ", org_cell(maps:get(variant,S,<<>>)),
     " / Day ", integer_to_binary(maps:get(day,S)),
     "  ", timestamp(maps:get(started,S)), "\n",
     "Program: ", org_cell(maps:get(cycle,S)), "\n",
     "Day title: ", org_cell(maps:get(title,S,<<>>)), "\n",
     "Instructions: ", org_cell(maps:get(day_note,S,<<>>)), "\n",
     "Plan revision: ", org_cell(maps:get(revision,Info,<<>>)),
     "   Planning mode: ", org_cell(maps:get(mode,Info,<<>>)),
     "   Plan trainer: ", org_cell(maps:get(coach,Info,<<>>)), "\n",
     "Mode: ", org_cell(maps:get(mode,S)), "   Coach: ", org_cell(maps:get(coach,S)), "\n",
     "Duration: ", integer_to_binary(maps:get(elapsed,S)), " seconds\n",
     "Notes: ", org_cell(maps:get(note,S)), "\n\n",
     org_row(columns()), "|-\n", [org_row(R) || R <- Rows]].

org_row(R) -> ["| ", lists:join(" | ", [org_cell(X) || X <- R]), " |\n"].
org_cell(X) -> binary:replace(text(X), <<"|">>, <<"\\vert{}">>, [global]).

text(B) when is_binary(B) ->
    binary:replace(B, [<<"\r">>, <<"\n">>, <<"\t">>, <<0>>], <<" ">>, [global]);
text(A) when is_atom(A) -> atom_to_binary(A);
text(I) when is_integer(I) -> integer_to_binary(I).
