%% Filesystem headroom for the DJ playback cache on Linux. Planning only
%% counts bytes from this cache's local media files. Kubo owns its blocks.
-module(erm_dj_disk).
-export([available/1,pressure_plan/6]).
-ifdef(TEST).
-export([parse_df/1]).
-endif.

-define(MAX_OUTPUT,16384).
-define(TIMEOUT_MS,2000).

available(Path) when is_list(Path); is_binary(Path) ->
    try
        Name = unicode:characters_to_list(Path),
        absolute = filename:pathtype(Name),
        {ok,Dir} = existing_path(Name),
        case [P || P <- ["/usr/bin/df","/bin/df"], filelib:is_regular(P)] of
            [Df|_] -> probe(Df,Dir);
            [] -> {error,df_unavailable}
        end
    catch
        error:{badmatch,{error,Reason}} -> {error,{space_probe_path,Reason}};
        error:{badmatch,_} -> {error,invalid_disk_path};
        error:badarg -> {error,invalid_disk_path};
        error:Reason -> {error,{space_probe,Reason}}
    end;
available(_) -> {error,invalid_disk_path}.

%% The playback tree is created only when its first track is admitted.
existing_path(Path) ->
    case file:read_file_info(Path) of
        {ok,_} -> {ok,Path};
        {error,enoent}=Error ->
            case filename:dirname(Path) of
                Path -> Error;
                Parent -> existing_path(Parent)
            end;
        Error -> Error
    end.

probe(Df,Dir) ->
    Port = open_port({spawn_executable,Df},[binary,exit_status,use_stdio,stderr_to_stdout,
        {args,["-Pk","--",Dir]}, {env,[{"LC_ALL","C"}]}]),
    Deadline = erlang:monotonic_time(millisecond) + ?TIMEOUT_MS,
    try collect(Port,Deadline,<<>>)
    after
        try erlang:port_close(Port) catch error:badarg -> ok end
    end.

collect(Port,Deadline,Acc) ->
    Wait = max(0,Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port,{data,Bytes}} when byte_size(Bytes) + byte_size(Acc) =< ?MAX_OUTPUT ->
            collect(Port,Deadline,<<Acc/binary,Bytes/binary>>);
        {Port,{data,_}} -> {error,df_output_limit};
        {Port,{exit_status,0}} -> parse_df(Acc);
        {Port,{exit_status,Code}} -> {error,{df_exit,Code}}
    after Wait -> {error,df_timeout}
    end.

parse_df(B) when is_binary(B), byte_size(B) =< ?MAX_OUTPUT ->
    case binary:split(B,<<"\n">>,[global,trim_all]) of
        [<<"Filesystem",_/binary>>,Row] ->
            %% Both the filesystem source and the mount point can have spaces.
            %% POSIX output guarantees a single data line and sizes in KiB.
            %% An ambiguous data line fails closed if a device or mount name
            %% itself contains another matching numeric column sequence.
            Columns = <<"[\\t ]+[0-9]+[\\t ]+[0-9]+[\\t ]+(-?[0-9]+)[\\t ]+[0-9]+%(?=[\\t ]+.)">>,
            case re:run(Row,Columns,[global,{capture,[1],binary}]) of
                {match,[[N]]} when byte_size(N) =< 24 -> {ok,max(0,binary_to_integer(N))*1024};
                _ -> {error,invalid_df_output}
            end;
        _ -> {error,invalid_df_output}
    end;
parse_df(_) -> {error,invalid_df_output}.

%% Available is free space before this admission. Treat it and all currently
%% held local bytes as the planning budget, and charge the requested reserve
%% alongside the incoming write. Both quota checks then use the same ordering.
pressure_plan(Cache,Locked,Incoming,Score,Reserve,Available)
  when is_map(Cache), (is_list(Locked) orelse is_map(Locked)),
       (is_number(Score) orelse Score =:= infinity), is_integer(Incoming), Incoming >= 0,
       is_integer(Reserve), Reserve >= 0, is_integer(Available), Available >= 0 ->
    case Reserve =:= 0 orelse Available >= Reserve + Incoming of
        true -> {ok,[]};
        false ->
            try
                {Local,Used} = maps:fold(fun(Id,#{track:=#{bytes:=Bytes}}=Entry,{Rows,Total})
                    when is_integer(Bytes),Bytes >= 0 ->
                        {Rows#{Id=>Entry#{bytes=>Bytes}},Total+Bytes}
                end,{#{},0},Cache),
                case erm_dj_ipfs:plan(Local,Locked,Incoming+Reserve,Score,Used+Available) of
                    {error,quota_exhausted} -> {error,insufficient_disk_space};
                    Result -> Result
                end
            catch error:_ -> {error,invalid_disk_inventory} end
    end;
pressure_plan(_,_,_,_,_,_) -> {error,invalid_disk_budget}.
