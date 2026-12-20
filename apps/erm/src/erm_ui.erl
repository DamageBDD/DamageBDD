%% Small themed GTKGS controls. The owner receives button clicks with the
%% supplied ID in the data field of the normal GTKGS event.
-module(erm_ui).

-export([
    theme/0,
    set_theme/1,
    apply_root/1,
    panel/2,
    card/1,
    card_alt/1,
    title/2,
    section/2,
    body_text/2,
    small_text/2,
    status_text/2,
    button/3,
    touch_button/3,
    paint_button/2,
    add/3,
    add_expand/3,
    spacer/2
]).

theme() ->
    erm_theme:current().

set_theme(Name) ->
    erm_theme:set_current(Name).

apply_root(Window) ->
    ok = ensure_style(),
    gtkgs:config(Window, {class, "erm-ui-root"}).

panel(Parent, Kind) ->
    Class = case Kind of
        root -> "erm-ui-root";
        card -> "erm-ui-card";
        card_alt -> "erm-ui-card-alt";
        _ -> "erm-ui-panel"
    end,
    create(frame, Parent, [{orient, vertical}, {hexpand, true}, {class, Class}]).

card(Parent) -> panel(Parent, card).
card_alt(Parent) -> panel(Parent, card_alt).

title(Parent, Text) -> label(Parent, Text, "erm-ui-title").
section(Parent, Text) -> label(Parent, Text, "erm-ui-section").
body_text(Parent, Text) -> label(Parent, Text, "erm-ui-body").
small_text(Parent, Text) -> label(Parent, Text, "erm-ui-small").
status_text(Parent, Text) -> label(Parent, Text, "erm-ui-status").

label(Parent, Text, Class) ->
    create(label, Parent, [{label, Text}, {class, Class}, {align, fill},
                           {wrap, true}, {max_width_chars, 56}]).

button(Parent, Id, Label) ->
    button(Parent, Id, Label, []).

touch_button(Parent, Id, Label) ->
    button(Parent, Id, Label, [{min_height, 44}]).

button(Parent, Id, Label, Options) ->
    create(button, Parent, [{class, "erm-ui-button"}, {data, Id}, {label, Label} | Options]).

paint_button(Button, true) ->
    gtkgs:config(Button, {class, "erm-ui-active"});
paint_button(Button, false) ->
    gtkgs:config(Button, {remove_class, "erm-ui-active"}).

%% GTKGS attaches each widget at creation. Apply layout to that child only.
add(Parent, Widget, Border) ->
    layout(Parent, Widget, Border, false).

add_expand(Parent, Widget, Border) ->
    layout(Parent, Widget, Border, true).

layout(Parent, Widget, Border, Expand) when is_integer(Border), Border >= 0 ->
    case {gtkgs:read(Parent, id), gtkgs:read(Widget, parent)} of
        {{gtkgs_ref, _, _} = Ref, Ref} ->
            gtkgs:config(Widget, [{margin, Border}, {expand, Expand}]);
        {{error, _} = Error, _} -> Error;
        {_, {error, _} = Error} -> Error;
        _ -> {error, wrong_parent}
    end.

spacer(Parent, Px) when is_integer(Px), Px >= 0 ->
    Dimension = case gtkgs:read(Parent, options) of
        #{orientation := horizontal} -> min_width;
        _ -> min_height
    end,
    gtkgs:create(frame, Parent, [{Dimension, Px}]).

create(Type, Parent, Options) ->
    ok = ensure_style(),
    gtkgs:create(Type, Parent, Options).

%% Shared by all owners of these controls. GTKGS updates the named provider
%% in place when the user changes appearance.
ensure_style() ->
    case lists:any(fun(#{name := Name}) -> Name =:= <<"erm_ui">> end, gtkgs:stylesheets()) of
        true -> ok;
        false -> gtkgs:set_themed_stylesheet(erm_ui, css())
    end.

css() ->
    <<".erm-ui-root {background:{{bg}};color:{{text}};}
.erm-ui-panel {background:{{surface}};}
.erm-ui-card,.erm-ui-card-alt {background:{{card}};border:1px solid {{border}};border-radius:10px;padding:12px;}
.erm-ui-card-alt {background:{{card_alt}};}
.erm-ui-title,.erm-ui-section,.erm-ui-body,.erm-ui-small,.erm-ui-status,button.erm-ui-button {
    font-family:{{font}};font-size:{{13px}};color:{{text}};
}
.erm-ui-title {font-size:{{19px}};font-weight:700;}
.erm-ui-section {font-size:{{16px}};font-weight:700;color:{{accent_text}};}
.erm-ui-small {font-size:{{12px}};color:{{muted}};}
.erm-ui-status {font-size:{{12px}};color:{{accent_text}};}
button.erm-ui-button {background:{{button}};font-weight:700;border:1px solid {{border}};border-radius:8px;padding:5px 10px;}
button.erm-ui-button:hover,button.erm-ui-button.erm-ui-active {background:{{button_active}};border-color:{{accent_text}};}
button.erm-ui-button:focus-visible {outline:2px solid {{focus}};outline-offset:2px;}
button.erm-ui-button:disabled {color:{{muted}};}
">>.
