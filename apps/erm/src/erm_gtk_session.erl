%% Reuse the session renderer. Only the ERM supervisor may start it on demand.
-module(erm_gtk_session).
-export([ensure_ready/0]).

-spec ensure_ready() -> ok | {error, term()}.
ensure_ready() ->
    try
        case whereis(gtkgs) of
            undefined ->
                case erm_sup:start_gtknode4_on_demand() of
                    {ok, _} -> await_renderer();
                    {error, _} = Error -> Error
                end;
            _ -> await_renderer()
        end
    catch
        exit:_ -> {error, gtk_unavailable};
        error:undef -> {error, gtk_unavailable}
    end.

await_renderer() ->
    case gtknode4:await_ready(5000) of
        ok ->
            case whereis(gtkgs) of
                undefined -> {error, gtk_unavailable};
                _ -> ok
            end;
        {error, _} = Error -> Error
    end.
