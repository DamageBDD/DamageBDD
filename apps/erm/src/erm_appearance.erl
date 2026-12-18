%% One editor for the desktop. Only the two sample cards use the draft.
%% Apply swaps CSS providers in place, without changing any app's widgets.
-module(erm_appearance).
-behaviour(gen_server).
-ifdef(ERM_APPEARANCE_ISOLATED).
-export([base_css/0,preview_css/1]).
-endif.
-export([show/0,start_link/0,close/0,status/0]).
-export([init/1,handle_call/3,handle_info/2,handle_cast/2,terminate/2]).

show() ->
    try
        case whereis(?MODULE) of
            undefined ->
                case whereis(gtkgs) of
                    undefined -> {ok,_} = erm_sup:start_gtknode4_on_demand();
                    _ -> ok
                end,
                ok = gtknode4:await_ready(5000),
                case start_window() of
                    {ok,_} -> ok;
                    {error,{already_started,Pid}} -> gen_server:call(Pid,show);
                    Error -> Error
                end;
            Pid -> gen_server:call(Pid,show)
        end
    catch _:_ -> {error,appearance_unavailable} end.

start_window() ->
    case whereis(erm_sup) of
        undefined -> gen_server:start({local,?MODULE},?MODULE,[],[]);
        Sup -> supervisor:start_child(Sup,#{id => ?MODULE,restart => temporary,
                                             start => {?MODULE,start_link,[]}})
    end.

start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).
close() ->
    case whereis(?MODULE) of undefined -> ok; Pid -> gen_server:stop(Pid) end.
status() ->
    case whereis(?MODULE) of undefined -> #{open => false}; Pid -> gen_server:call(Pid,status) end.

init([]) ->
    process_flag(trap_exit,true),
    Mon = monitor(process,gtkgs:server()),
    Read = erm_theme:read(),
    {Current,Repair} = case Read of
        {ok,Value} -> {Value,false};
        {error,_} -> {erm_theme:settings(),true}
    end,
    try
        ok = gtkgs:set_themed_stylesheet(erm_appearance_style,base_css()),
        Buttons = window(),
        S = paint(#{settings => Current,draft => Current,buttons => Buttons,monitor => Mon,repair => Repair}),
        case Read of
            {ok,_} -> ok;
            {error,_} -> notice("Saved appearance could not be read. Apply a new choice to replace it.")
        end,
        ok = gtkgs:config(appearance_window,{show,true}),
        {ok,S}
    catch Class:Reason:Trace ->
        release(),
        erlang:raise(Class,Reason,Trace)
    end.

handle_call(show,_,S) -> {reply,gtkgs:config(appearance_window,{show,true}),S};
handle_call(status,_,S) ->
    View = maps:with([settings,draft],S),
    {reply,View#{open => true,dirty => dirty(S)},S};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(_,S) -> {noreply,S}.

handle_info({gtkgs,appearance_window,Event,_,_},S) when Event =:= destroy; Event =:= hidden ->
    {stop,normal,S};
handle_info({'DOWN',Ref,process,_,_},#{monitor := Ref} = S) -> {stop,normal,S};
handle_info({gtkgs,_,click,cancel,_},S) -> {stop,normal,S};
handle_info({gtkgs,_,click,Action,_},S) -> {noreply,action(Action,S)};
handle_info({appearance_changed,Current},#{settings := Old} = S) when Current =/= Old ->
    case maps:get(draft,S) =/= Old of
        true ->
            Next = paint(S#{settings := Current,repair := false}),
            notice("Appearance changed elsewhere. Revert to load it or apply your preview."),
            {noreply,Next};
        false -> {noreply,paint(S#{settings := Current,draft := Current,repair := false})}
    end;
handle_info(_,S) -> {noreply,S}.

dirty(#{settings := A,draft := B,repair := Repair}) -> Repair orelse A =/= B.

action({choose,K,V},#{draft := D} = S) ->
    case is_map_key(K,D) andalso lists:member(V,erm_theme:options(K)) of
        true -> paint(S#{draft := D#{K := V}});
        false -> S
    end;
action(defaults,S) -> paint(S#{draft := erm_theme:defaults()});
action(revert,#{settings := Current} = S) -> paint(S#{draft := Current});
action(apply,#{draft := D} = S) ->
    case erm_theme:save(D) of
        ok -> paint(S#{settings := D,repair := false});
        {error,{appearance_write,_}} ->
            notice("Could not save appearance. Check your ERM configuration folder and retry."),S;
        {error,_} ->
            notice("The renderer could not apply this appearance. Your preview is still available."),S
    end;
action(_,S) -> S.

notice(Text) -> gtkgs:config(appearance_notice,[{label,Text},{show,true}]).

paint(#{buttons := Buttons,draft := Draft,settings := Current} = S) ->
    ok = gtkgs:set_stylesheet(erm_appearance_preview,preview_css(Draft)),
    ok = gtkgs:config(appearance_notice,{show,false}),
    [begin
        Selected = maps:get(K,Draft) =:= V,
        Classes = case Selected of true -> [Base," chosen"]; false -> Base end,
        Caption = case Selected of true -> ["✓  ",title(V)]; false -> title(V) end,
        ok = gtkgs:config(Ref,[{classes,unicode:characters_to_binary(Classes)},{label,Caption}])
    end || {Ref,K,V,Base} <- Buttons],
    ok = gtkgs:config(appearance_current,{label,["In use    ·    ",title(maps:get(theme,Current))]}),
    ok = gtkgs:config(appearance_state,{label,case dirty(S) of
        true -> "Preview only"; false -> "Up to date" end}),
    ok = gtkgs:config(appearance_apply,{enable,dirty(S)}),
    ok = gtkgs:config(appearance_revert,{enable,dirty(S)}),
    S.

window() ->
    Win = w(window,appearance_window,gtkgs:server(),[{title,"Theme & Appearance"},
        {wm_class,"erm_appearance"},{wm_instance,"erm_appearance"},{class,"erm_appearance"},
        {width,850},{height,705},{min_width,470},{min_height,425},{show,false}]),
    Root = box(Win,vertical,0,"",[{expand,true}]),
    Head = box(Root,horizontal,12,"ap_head",[]),
    label(Head,"Theme & Appearance","ap_title"),
    gap(Head),
    w(label,appearance_current,Head,[{class,"ap_status"},{valign,center}]),
    w(label,appearance_notice,Root,[{class,"ap_notice"},{wrap,true},{show,false}]),
    Scroll = w(scrolled,undefined,Root,[{orient,vertical},{expand,true},{hscroll,automatic},{vscroll,automatic}]),
    Page = box(Scroll,vertical,14,"ap_page",[{hexpand,true}]),
    Preview = box(Page,horizontal,14,"ap_example",[{homogeneous,true}]),
    sample(Preview,"GYM","Upper body","Day 2    ·    4 movements","Start session"),
    sample(Preview,"SHOP","Your basket","2 items    ·    6,400 sats","View basket"),
    Theme = group(Page,theme,"Colour theme"),
    Accent = group(Page,accent,"Accent"),
    Type = box(Page,horizontal,18,"",[{homogeneous,true}]),
    Font = group(Type,font,"Typeface"),
    Scale = group(Type,scale,"App text size"),
    w(label,undefined,Page,[{label,"Gym and Shop use all four settings. The panel, launcher menu and file picker keep their fixed text sizes."},
                            {align,fill},{class,"ap_sub"},{wrap,true},{max_width_chars,72}]),
    Foot = box(Root,horizontal,8,"ap_footer",[]),
    button(Foot,undefined,defaults,"Defaults",""),
    button(Foot,appearance_revert,revert,"Revert",""),
    gap(Foot),
    w(label,appearance_state,Foot,[{class,"ap_sub"},{valign,center}]),
    button(Foot,undefined,cancel,"Close",""),
    button(Foot,appearance_apply,apply,"Apply","ap_apply"),
    Theme ++ Accent ++ Font ++ Scale.

sample(P,App,Heading,Detail,Action) ->
    C = box(P,vertical,6,"ap_sample",[{hexpand,true}]),
    label(C,App,"ap_kicker"),
    label(C,Heading,"ap_large"),
    label(C,Detail,"ap_detail"),
    w(label,undefined,C,[{class,"ap_action"},{label,Action},{align,start}]).

group(P,K,Text) ->
    C = box(P,vertical,7,"",[{hexpand,true},{valign,start}]),
    label(C,Text,"ap_section"),
    Values = erm_theme:options(K),
    Row = w(flow,undefined,C,[{spacing,6},{homogeneous,true},{hexpand,true},
                               {min_children,1},{max_children,length(Values)}]),
    [begin
        Base = option_class(K,V),
        Ref = button(Row,undefined,{choose,K,V},title(V),Base),
        {Ref,K,V,Base}
    end || V <- Values].

option_class(theme,V) -> "ap_theme ap_" ++ atom_to_list(V);
option_class(accent,V) -> "ap_accent ap_" ++ atom_to_list(V);
option_class(_,_) -> "ap_choice".

title(damage_dark) -> "Damage Dark";
title(midnight) -> "Midnight";
title(amber_terminal) -> "Amber Terminal";
title(clean_light) -> "Clean Light";
title(default) -> "Theme";
title(mint) -> "Mint";
title(blue) -> "Blue";
title(violet) -> "Violet";
title(gold) -> "Gold";
title(sans) -> "Sans";
title(mono) -> "Mono";
title(Scale) when is_integer(Scale) -> [integer_to_list(Scale),"%"].

gap(P) -> w(frame,undefined,P,[{hexpand,true}]).
label(P,T,Class) -> w(label,undefined,P,[{label,T},{align,fill},{class,Class},{wrap,true}]).
box(P,Orient,Spacing,C,Opts) ->
    w(frame,undefined,P,[{orient,Orient},{spacing,Spacing},{class,C}|Opts]).
button(P,Name,Data,Text,C) ->
    w(button,Name,P,[{label,Text},{data,Data},{class,C},{valign,center}]).
w(Type,undefined,P,Opts) -> {gtkgs_ref,_,_} = gtkgs:create(Type,P,Opts);
w(Type,Name,P,Opts) -> {gtkgs_ref,_,_} = gtkgs:create(Type,Name,P,Opts).

terminate(_,_) -> release().
release() ->
    try gtkgs:destroy(appearance_window) catch _:_ -> ok end,
    [try gtkgs:remove_stylesheet(Name) catch _:_ -> ok end ||
        Name <- [erm_appearance_preview,erm_appearance_style]],
    ok.

base_css() ->
    [<<".erm_appearance {background:{{bg}};color:{{text}};font-family:{{font}};font-size:14px;}
.erm_appearance label,.erm_appearance button label {color:inherit;}
.erm_appearance scrolledwindow,.erm_appearance viewport {background:transparent;}
.erm_appearance .ap_page {padding:18px 24px;}
.erm_appearance .ap_head {padding:17px 24px;background:{{surface}};border-bottom:1px solid {{border}};}
.erm_appearance .ap_title {font-size:23px;font-weight:800;letter-spacing:-0.7px;}
.erm_appearance .ap_status {background:{{tint}};color:{{accent_text}};border-radius:9px;padding:7px 10px;font-size:12px;font-weight:700;}
.erm_appearance .ap_section {font-size:15px;font-weight:700;}
.erm_appearance .ap_sub {color:{{muted}};font-size:13px;}
.erm_appearance .ap_notice {background:{{warning_tint}};color:{{warning}};padding:10px;}
.erm_appearance .ap_footer {padding:14px 22px;background:{{surface}};border-top:1px solid {{border}};}
.erm_appearance flowboxchild {background:none;border:0;padding:0;}
.erm_appearance button {background:{{card}};border:1px solid {{border}};color:{{text}};border-radius:10px;
    padding:3px 10px;min-height:34px;min-width:10px;box-shadow:none;text-shadow:none;font-size:13px;font-weight:600;}
.erm_appearance button:hover {background:{{hover}};}
.erm_appearance button.chosen {color:{{accent_text}};background:{{tint}};border-color:{{accent_text}};}
.erm_appearance button:focus-visible {outline:2px solid {{focus}};outline-offset:2px;}
.erm_appearance button.ap_apply {padding:3px 22px;background:{{accent}};color:{{on_accent}};border-color:{{accent}};}
.erm_appearance button.ap_apply:hover {background:{{accent_hover}};}
.erm_appearance button:disabled {color:{{muted}};border-color:{{border}};background:{{card_alt}};}
.erm_appearance button.ap_theme {min-height:45px;}
">>,
     [erm_theme:render([".erm_appearance button.ap_theme.ap_",atom_to_list(T),
         " {background:{{surface}};color:{{text}};box-shadow:inset 0 -4px {{accent}};}",
         ".erm_appearance button.ap_theme.ap_",atom_to_list(T),
         ".chosen {border:2px solid {{accent_text}};color:{{accent_text}};}"],
         (erm_theme:defaults())#{theme := T}) || T <- erm_theme:names()]].

preview_css(Draft) ->
    [erm_theme:render(<<".erm_appearance .ap_example {background:{{bg}};font-family:{{font}};padding:12px;border-radius:14px;}
.erm_appearance .ap_sample {background:{{card}};color:{{text}};padding:13px 17px;border:1px solid {{border}};border-radius:12px;}
.erm_appearance .ap_kicker {font-size:{{11px}};color:{{accent_text}};letter-spacing:1px;font-weight:800;}
.erm_appearance .ap_large {font-size:{{21px}};font-weight:700;}
.erm_appearance .ap_detail {font-size:{{14px}};color:{{muted}};}
.erm_appearance .ap_action {background:{{accent}};color:{{on_accent}};font-size:{{13px}};font-weight:700;
    border-radius:8px;padding:7px 12px;margin-top:3px;}
">>,Draft),
     [erm_theme:render([".erm_appearance button.ap_accent.ap_",atom_to_list(Choice),
        " {box-shadow:inset 0 -4px {{accent}};}"],Draft#{accent := Choice}) ||
          Choice <- erm_theme:options(accent)]].
