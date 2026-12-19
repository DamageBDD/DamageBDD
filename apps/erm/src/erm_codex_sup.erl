%% A failed conversation must never be restarted with the same outbound
%% prompt. Reopen it explicitly and resume its persisted Codex thread.
-module(erm_codex_sup).
-behaviour(supervisor).
-export([start_link/0, init/1, session/1]).

start_link() -> supervisor:start_link({local,?MODULE},?MODULE,[]).
init([]) -> {ok,{#{strategy=>one_for_one,intensity=>5,period=>10},[]}}.

%% Lazy installation also supports the standalone Workbench escript.
ensure() ->
    case whereis(?MODULE) of
        undefined ->
            case whereis(erm_sup) of
                undefined ->
                    case start_link() of
                        {ok,P} -> unlink(P), ok;
                        {error,{already_started,_}} -> ok;
                        _ -> error(supervisor_unavailable)
                    end;
                Root ->
                    Spec = #{id=>?MODULE,start=>{?MODULE,start_link,[]},
                        type=>supervisor,restart=>permanent,shutdown=>infinity},
                    case supervisor:start_child(Root,Spec) of
                        {ok,_} -> ok;
                        {error,{already_started,_}} -> ok;
                        _ -> error(supervisor_unavailable)
                    end
            end;
        _ -> ok
    end.

session(#{home:=H,id:=Id,token:=T}=Binding) ->
    ensure(),
    Spec = #{id=>{H,Id,T},start=>{erm_codex_session,start_link,[Binding]},
             restart=>temporary,shutdown=>10000,modules=>[erm_codex_session]},
    case supervisor:start_child(?MODULE,Spec) of
        {error,{already_started,Pid}} -> {ok,Pid};
        {ok,Pid} -> {ok,Pid};
        _ -> {error,<<"Could not start the Codex session">>}
    end.
