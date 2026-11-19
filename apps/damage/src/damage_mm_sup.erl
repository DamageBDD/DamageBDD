%% Apache-2.0. Boot-safe supervisor. The controller retries failed starts at a bounded rate.
-module(damage_mm_sup).
-behaviour(supervisor).
-export([start_link/0,init/1,child_spec/0,with_child/1,ensure_started/0,
         add/2,del/1,where/1,list/0,reconcile_from_env/0,worker_spec/2]).
start_link() -> supervisor:start_link({local,?MODULE},?MODULE,[]).
child_spec() -> #{id=>?MODULE,start=>{?MODULE,start_link,[]},restart=>permanent,
                  shutdown=>infinity,type=>supervisor,modules=>[?MODULE]}.
init([]) ->
    {ok,{{one_for_one,5,60},[#{id=>damage_mm_control,start=>{damage_mm_control,start_link,[]},
        restart=>permanent,shutdown=>10000,type=>worker,modules=>[damage_mm_control]},
        #{id=>damage_mm_topup_monitor,start=>{damage_mm_topup_monitor,start_link,[]},
          restart=>permanent,shutdown=>5000,type=>worker,modules=>[damage_mm_topup_monitor]},
        #{id=>damage_mm_allocation_balance,start=>{damage_mm_allocation_balance,start_link,[]},
          restart=>permanent,shutdown=>5000,type=>worker,modules=>[damage_mm_allocation_balance]}]}}.
%% Installer wraps the EXISTING damage_sup:init/1 result, preserving its other children.
%% Remove only the obsolete singleton/MM supervisor specs before adding one replacement.
with_child({ok,{Flags,Children}}) when is_list(Children) ->
    Keep=[X||X<-Children,not old_mm(X)],
    {ok,{Flags,Keep++[child_spec()]}};
with_child(Other) -> Other.
old_mm(#{id:=Id}) -> Id=:=damage_mm orelse Id=:=damage_mm_sup;
old_mm({Id,_,_,_,_,_}) -> Id=:=damage_mm orelse Id=:=damage_mm_sup;
old_mm(_) -> false.
ensure_started() ->
    case whereis(?MODULE) of
        P when is_pid(P)->{ok,P};
        undefined->
            case whereis(damage_sup) of
                undefined->{error,damage_supervisor_not_running};
                _->case supervisor:start_child(damage_sup,child_spec()) of
                       {error,already_present}->supervisor:restart_child(damage_sup,?MODULE);
                       Other->Other
                   end
            end
    end.
add(S,_LegacyRules) ->
    %% Legacy rule/budget defaults do not opt in to real trading.
    Sym=damage_mm_math:symbol(S),
    case where(Sym) of
        P when is_pid(P)->{ok,P};
        undefined->supervisor:start_child(?MODULE,worker_spec(Sym,damage_mm_config:load(Sym)))
    end.
del(S) -> damage_mm:pause(S).
where(S) -> damage_mm:where(S).
list() -> [{binary_to_list(S),P}||{{damage_mm,S},P,worker,_}<-supervisor:which_children(?MODULE)].
reconcile_from_env() -> damage_mm_control:sync().
worker_spec(S,C) -> #{id=>{damage_mm,S},start=>{damage_mm,start_link,[[{symbol,S},{config,C}]]},
    restart=>temporary,shutdown=>10000,type=>worker,modules=>[damage_mm]}.
