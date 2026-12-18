%% Test renderer only. Record CSS received at the protocol boundary, without
%% exposing templates through the public GTKGS API or claiming pixel fidelity.
-module(erm_appearance_fake).
-behaviour(gtknode4_backend).
-export([init/1, handle_command/2, handle_cast/2, terminate/2]).

init(Opts) ->
    ets:new(?MODULE,[named_table,private]),
    gtknode4_fake:init(Opts).

handle_command({set_stylesheet,Name,Css},S) ->
    case ets:take(?MODULE,{reject,Name}) of
        [] ->
            N = ets:update_counter(?MODULE,{count,Name},1,{{count,Name},0}),
            true = ets:insert(?MODULE,{Name,{N,Css}}),
            {reply,ok,S};
        [_] -> {reply,{error,stylesheet_failed},S}
    end;
handle_command({remove_stylesheet,Name},S) ->
    ets:delete(?MODULE,Name),
    {reply,ok,S};
handle_command({inspect_sheet,Name},S) ->
    {reply,ets:lookup_element(?MODULE,Name,2,undefined),S};
handle_command({reject_once,Name},S) ->
    ets:insert(?MODULE,{{reject,Name},true}),
    {reply,ok,S};
handle_command(C,S) -> gtknode4_fake:handle_command(C,S).

handle_cast(C,S) -> gtknode4_fake:handle_cast(C,S).
terminate(R,S) -> gtknode4_fake:terminate(R,S).
