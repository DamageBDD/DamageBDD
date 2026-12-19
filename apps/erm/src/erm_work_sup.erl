%% Part of the desktop node. No distribution name, cookie or CLI lifetime.
-module(erm_work_sup).
-behaviour(supervisor).
-export([start_link/0,init/1,allowed/0]).

%% Even a misconfigured root service must not process desktop downloads.
%% Check kernel credentials, including saved IDs. Never trust $USER.
allowed() ->
    try
        {ok,Status} = file:read_file("/proc/self/status"),
        {match,[Id,Id,Id,Id]} = re:run(Status,
            <<"^Uid:\\s+(\\d+)\\s+(\\d+)\\s+(\\d+)\\s+(\\d+)$">>,
            [multiline,{capture,all_but_first,binary}]),
        Id =/= <<"0">> andalso binary_to_integer(Id) =:= erm_work_os:uid()
    catch _:_ -> false end.

start_link() ->
    Options = application:get_env(erm,work_verification,#{}),
    case allowed() andalso is_map(Options) andalso maps:get(enabled,Options,true) =:= true of
        true ->
            case maps:get(profile,Options,eunit) of
                Profile when Profile =:= eunit; Profile =:= compile; Profile =:= check ->
                    supervisor:start_link({local,?MODULE},?MODULE,atom_to_binary(Profile));
                _ ->
                    logger:warning("Ignoring invalid ERM work_verification profile"),
                    ignore
            end;
        false -> ignore
    end.

init(Profile) ->
    Manager = #{id=>erm_work_control,start=>{erm_work_control,start_link,[Profile]},
                restart=>permanent,shutdown=>5000,type=>worker},
    {ok,{#{strategy=>one_for_one,intensity=>5,period=>30},[Manager]}}.
