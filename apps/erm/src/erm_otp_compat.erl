%% Compatibility helpers for removing deprecated bare catch expressions while
%% preserving their documented return values.
-module(erm_otp_compat).

-export([catch_value/1, destroy_wx/0]).

-spec catch_value(fun(() -> term())) -> term().
catch_value(Fun) when is_function(Fun, 0) ->
    try
        Fun()
    catch
        throw:Term -> Term;
        exit:Reason -> {'EXIT', Reason};
        error:Reason:Stack -> {'EXIT', {Reason, Stack}}
    end.

%% wx is deliberately optional in the GTK userspace release. Cleanup must
%% never load/start it or create an environment merely to stop one. The
%% documented wx destroy API has arity zero and uses the caller's environment.
-spec destroy_wx() -> ok.
destroy_wx() ->
    %% Obtain the actual loaded module dynamically: a literal private-call
    %% argument can otherwise be folded into a static wx import by the compiler.
    Loaded = maps:from_list([{M, M} || {M, _File} <- code:all_loaded()]),
    case maps:find(wx, Loaded) of
        error -> ok;
        {ok, Module} ->
            try destroy_loaded_wx(Module)
            catch _:_ -> ok end
    end.

%% Keep the optional remote calls behind a capability check. A dynamic module
%% avoids a hard release/xref dependency from ordinary ERM shutdown onto wx.
destroy_loaded_wx(Module) ->
    case erlang:function_exported(Module, get_env, 0) andalso
         erlang:function_exported(Module, destroy, 0) of
        false -> ok;
        true ->
            case Module:get_env() of
                undefined -> ok;
                false -> ok;
                _Environment -> Module:destroy(), ok
            end
    end.
