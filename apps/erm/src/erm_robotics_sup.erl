-module(erm_robotics_sup).
-behaviour(supervisor).
-export([start_link/0,init/1,start_under_erm/0,start_ui/0]).
start_link()->supervisor:start_link({local,?MODULE},?MODULE,[]).
init([])->{ok,{#{strategy=>one_for_one,intensity=>3,period=>10},[]}}.
start_under_erm()->
    Spec=#{id=>?MODULE,start=>{?MODULE,start_link,[]},restart=>temporary,type=>supervisor},
    case supervisor:start_child(erm_sup,Spec) of
        {ok,P}->{ok,P}; {error,{already_started,P}}->{ok,P}; E->E
    end.
start_ui()->
    case start_under_erm() of
        {ok,Sup}->
            Child=#{id=>erm_robotics_app,start=>{erm_robotics_app,start_link,[]},restart=>temporary},
            case supervisor:start_child(Sup,Child) of
                {error,{already_started,Pid}} -> Pid ! present, {ok,Pid};
                Result -> Result
            end;
        E->E
    end.
