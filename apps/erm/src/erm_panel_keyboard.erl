%% The panel owns the user's Auto preference. Show and Hide are transient
%% requests for the renderer that owns the currently focused input.
-module(erm_panel_keyboard).
-export([init/1, poll/1, action/2]).
-ifdef(TEST).
-export([load/1, save/2]).
-endif.
-include_lib("kernel/include/file.hrl").

init(#{edge:=Edge,height:=Height}) ->
    Auto = load(path()),
    S = #{auto=>Auto,status=>idle,edge=>Edge,height=>Height},
    publish(S).

poll(S) -> update(erm_panel_x11:keyboard(poll),S).

action(toggle,S) -> update(erm_panel_x11:keyboard(toggle),S);
action(automatic,#{auto:=Old}=S) ->
    Auto = not Old,
    Next = publish(S#{auto=>Auto}),
    case save(path(),Auto) of
        ok -> Next;
        {error,Reason} ->
            logger:warning("ERM keyboard preference applies to this session only (~p)",[Reason]),
            Next
    end.

publish(#{auto:=Auto,edge:=Edge,height:=Height}=S) ->
    update(erm_panel_x11:keyboard({auto,Auto,Edge,Height}),S).

update({error,_},S) -> S;
update(Status,S) when Status=:=hidden; Status=:=visible; Status=:=idle; Status=:=armed ->
    S#{status=>Status}.

path() -> filename:join(filename:basedir(user_config,"erm"),"keyboard-auto").

%% Auto defaults to hardware detection. The renderer checks devices locally
%% while a field is focused, independently of old launcher flags.
load(Path) ->
    case file:read_link_info(Path) of
        {ok,#file_info{type=regular,size=N}} when N =< 4 ->
            file:read_file(Path) =/= {ok,<<"off\n">>};
        _ -> true
    end.

save(Path,Auto) ->
    case file:read_link_info(Path) of
        {ok,#file_info{type=regular}} -> replace(Path,Auto);
        {error,enoent} -> replace(Path,Auto);
        _ -> {error,unsafe_path}
    end.

replace(Path,Auto) ->
    Temp = Path ++ "." ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8))),
    Data = case Auto of true -> <<"on\n">>; false -> <<"off\n">> end,
    case filelib:ensure_dir(Path) of
        ok ->
            case file:write_file(Temp,Data,[exclusive,raw,binary]) of
                ok ->
                    try file:rename(Temp,Path)
                    after file:delete(Temp) end;
                Error -> Error
            end;
        Error -> Error
    end.
