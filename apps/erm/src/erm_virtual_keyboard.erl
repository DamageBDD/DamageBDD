%% The GTK process owns focus, keys and completion. No key messages,
%% active field values or PAM responses belong in an Erlang keyboard process.
-module(erm_virtual_keyboard).

-export([enabled/0, options/1, set_mode/2, port_env/1]).
-export_type([mode/0]).

-type mode() :: alphanumeric | numeric | symbols | password | pin.

%% Query the negotiated renderer, including an explicit desktop opt-out.
-spec enabled() -> boolean().
enabled() ->
    try whereis(gtknode4) =/= undefined andalso gtknode4:status() of
        #{ready := true, capabilities := #{virtual_keyboard := true}} -> true;
        _ -> false
    catch
        exit:_ -> false
    end.

%% Use options/1 at creation time for secrets. A subsequent layout switch
%% deliberately omits {secret,false} so a masked field stays masked.
-spec options(mode()) -> [{atom(), atom()}].
options(alphanumeric) -> [{input_purpose, alphanumeric}];
options(numeric) -> [{input_purpose, digits}];
options(symbols) -> [{input_purpose, symbols}];
options(password) -> [{secret, true}, {input_purpose, password}];
options(pin) -> [{secret, true}, {input_purpose, pin}].

-spec set_mode(term(), mode()) -> ok | {error, term()}.
set_mode(Field, Mode) ->
    case enabled() of
        true -> gtkgs:config(Field, options(Mode));
        false -> {error, keyboard_unavailable}
    end.

%% Explicit port options override sys.config. In auto mode the renderer
%% inherits the environment, including ERM_LAYOUT_PROFILE=pinephone.
port_env(Env) ->
    Key = "ERM_VIRTUAL_KEYBOARD",
    case {lists:keymember(Key, 1, Env), application:get_env(erm, virtual_keyboard, auto)} of
        {false, true} -> [{Key, "1"} | Env];
        {false, false} -> [{Key, "0"} | Env];
        _ -> Env
    end.
