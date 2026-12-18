-module(erm_theme).
-compile({no_auto_import, [get/1]}).

-include_lib("wx/include/wx.hrl").
-include_lib("kernel/include/file.hrl").

-export([
    defaults/0, options/1, settings/0, path/0, read/0, save/1, write/1, valid/1, render/2,
    current/0,
    set_current/1,
    names/0,
    get/1,
    color/2,
    font/2,
    spacing/2
]).

-define(APP, erm).

%% All settings come from fixed choices. No saved value is inserted into CSS,
%% used as a module name, or decoded as an atom.
names() -> [damage_dark, midnight, amber_terminal, clean_light].

options(theme) -> names();
options(accent) -> [default,mint,blue,violet,gold];
options(font) -> [default,sans,mono];
options(scale) -> [90,100,110,120].

defaults() -> #{theme => damage_dark, accent => default, font => default, scale => 100}.

path() -> filename:join(filename:basedir(user_config,"erm"),"appearance.json").

%% Respect the previous process-wide selection on an in-place upgrade until
%% the user first saves. Panel and portal processes read the same small file.
initial() ->
    Name = persistent_term:get({?APP,theme},application:get_env(erm,theme,damage_dark)),
    case lists:member(Name,names()) of
        true -> (defaults())#{theme := Name};
        false -> defaults()
    end.

settings() ->
    case read() of {ok,S} -> S; {error,_} -> initial() end.

read() ->
    Path = path(),
    case file:read_link_info(Path) of
        {error,enoent} -> {ok,initial()};
        {ok,#file_info{type = regular,size = Size}} when Size =< 4096 ->
            case file:read_file(Path) of
                {ok,B} -> decode(B);
                Error -> Error
            end;
        {ok,_} -> {error,invalid_appearance};
        Error -> Error
    end.

decode(B) ->
    try
        #{<<"version">> := 1} = Values = json:decode(B),
        Decoded = maps:map(fun(K,_) ->
            Stored = maps:get(atom_to_binary(K),Values),
            [V] = [X || X <- options(K),encoded(X) =:= Stored],
            V
        end,defaults()),
        {ok,Decoded}
    catch error:_ -> {error,invalid_appearance} end.

encoded(V) when is_atom(V) -> atom_to_binary(V);
encoded(V) when is_integer(V) -> V.

valid(S) ->
    is_map(S) andalso map_size(S) =:= 4 andalso
    lists:all(fun(K) -> lists:member(maps:get(K,S,undefined),options(K)) end,
              maps:keys(defaults())).

current() -> maps:get(theme,settings()).

set_current(Name) ->
    case lists:member(Name,names()) of
        true -> save((settings())#{theme := Name});
        false -> {error,{unknown_theme,Name}}
    end.

%% The registry serializes live replacement and publication with opening or
%% closing a window. Headless clients may save without starting GTK.
save(S) ->
    case valid(S) of
        false -> {error,invalid_appearance};
        true ->
            case whereis(gtkgs) of
                undefined -> write(S);
                Pid ->
                    try gen_server:call(Pid,{save_appearance,S},infinity)
                    catch exit:_ -> {error,renderer_unavailable} end
            end
    end.

write(S) ->
    case valid(S) of
        true ->
            Path = path(),
            case file:read_link_info(Path) of
                {ok,#file_info{type = regular}} -> publish(Path,S);
                {error,enoent} -> publish(Path,S);
                {ok,_} -> {error,unsafe_path};
                {error,_} = Error -> Error
            end;
        false -> {error,invalid_appearance}
    end.

publish(Path,S) ->
    Bytes = json:encode(S#{version => 1}),
    Temp = Path ++ "." ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8))),
    try
        ok = filelib:ensure_dir(Path),
        {ok,F} = file:open(Temp,[write,binary,raw,exclusive]),
        try
            try
                ok = file:change_mode(Temp,8#600),
                ok = file:write(F,Bytes),
                ok = file:sync(F)
            after ok = file:close(F) end,
            file:rename(Temp,Path)
        after file:delete(Temp) end
    catch error:{badmatch,{error,R}} -> {error,R} end.

%% Expand before GtkCssProvider sees the sheet. This works with GTK4 builds
%% that predate CSS custom properties and keeps providers independently scoped.
render(Template,S) ->
    true = valid(S),
    Tokens = tokens(S),
    [Start|Parts] = binary:split(unicode:characters_to_binary(Template),<<"{{">>,[global]),
    iolist_to_binary([Start,[begin
        [Key,Tail] = binary:split(Part,<<"}}">>),
        [token(Key,Tokens,maps:get(scale,S)),Tail]
    end || Part <- Parts]]).

token(<<N:2/binary,"px">>,_,Scale) ->
    Pixels = binary_to_integer(N),
    true = Pixels >= 10,
    [integer_to_binary((Pixels*Scale+50) div 100),"px"];
token(Key,Tokens,_) -> maps:get(Key,Tokens).

tokens(#{theme := Name,accent := Choice,font := Font}) ->
    Colors = palette(Name),
    #{bg := Bg, surface := Surface,
      button := Hover, button_active := Active} = Colors,
    Accent = accent(Choice,Colors),
    Light = Name =:= clean_light,
    Ink = {16,23,31},
    Hero = case Light of true -> {26,40,57}; false -> mix(Bg,Ink,60) end,
    AccentText = case Light of true -> mix(Accent,{0,0,0},52); false -> Accent end,
    Status = case Light of
        true -> #{good => {15,108,70},danger => {168,41,52},warning => {124,69,2},
                  info => {31,85,153},secondary => {101,66,159}};
        false -> #{good => maps:get(good,Colors),danger => {255,149,147},warning => {255,208,119},
                   info => {153,206,255},secondary => {210,182,255}}
    end,
    All = maps:merge(Colors,Status),
    Roles = All#{accent => Accent,on_accent => Ink,accent_text => AccentText,
                 accent_hover => mix(Accent,{255,255,255},20),
                 input => case Light of true -> Surface; false -> Bg end,
                 hover => Hover,active => Active,focus => AccentText,
                 tint => mix(Surface,Accent,12),danger_tint => mix(Surface,maps:get(danger,All),10),
                 warning_tint => mix(Surface,maps:get(warning,All),10),
                 hero => Hero,hero_alt => mix(Hero,Accent,20),
                 hero_text => {249,251,253},hero_muted => {205,218,230},
                 hero_accent => mix(Accent,{255,255,255},15)},
    Family = case mono(Font,Name) of
        true -> <<"'DejaVu Sans Mono', monospace">>;
        false -> <<"'Inter', 'Noto Sans', sans-serif">>
    end,
    M = maps:from_list([{atom_to_binary(K),hex(RGB)} || {K,RGB} <- maps:to_list(Roles)]),
    M#{<<"font">> => Family}.

mono(default,amber_terminal) -> true;
mono(mono,_) -> true;
mono(_,_) -> false.

accent(default,Colors) -> maps:get(accent,Colors);
accent(mint,_) -> {96,229,196};
accent(blue,_) -> {129,190,255};
accent(violet,_) -> {201,170,255};
accent(gold,_) -> {255,196,60}.

mix({A,B,C},{X,Y,Z},Pct) ->
    F = fun(L,R) -> (L*(100-Pct)+R*Pct+50) div 100 end,
    {F(A,X),F(B,Y),F(C,Z)}.

hex({R,G,B}) -> <<"#",(binary:encode_hex(<<R,G,B>>,lowercase))/binary>>.

%% The legacy wx helpers use the very same RGB tuples. Resolve native wx
%% weights only in font/2, so palette lookup needs no initialized wx driver.
get(Name) ->
    Body = case Name of
        amber_terminal -> #{family => ?wxFONTFAMILY_TELETYPE};
        _ -> #{}
    end,
    #{colors => palette(Name),
      fonts => #{title => #{size => 14,weight => bold},section => #{size => 12,weight => bold},
                 body => Body#{size => 10},small => Body#{size => 9},
                 button => #{size => 10,weight => bold}},
      spacing => #{xs => 4,sm => 8,md => 12,lg => 16,xl => 24}}.

color(accent,ThemeName) -> accent(maps:get(accent,settings()),palette(ThemeName));
color(Key,ThemeName) -> maps:get(Key,palette(ThemeName)).

font(Key,ThemeName) ->
    Spec = maps:get(Key,maps:get(fonts,get(ThemeName))),
    #{scale := Scale,font := Font} = settings(),
    Family = case mono(Font,ThemeName) of
        true -> ?wxFONTFAMILY_TELETYPE;
        false -> ?wxFONTFAMILY_DEFAULT
    end,
    Weight = case maps:get(weight,Spec,normal) of
        bold -> ?wxFONTWEIGHT_BOLD;
        normal -> ?wxFONTWEIGHT_NORMAL
    end,
    wxFont:new((maps:get(size,Spec)*Scale+50) div 100,Family,?wxFONTSTYLE_NORMAL,Weight).

spacing(Key,ThemeName) -> maps:get(Key,maps:get(spacing,get(ThemeName))).

palette(damage_dark) ->
    #{
        bg => {32, 37, 41},
        surface => {40, 46, 52},
        card => {48, 55, 62},
        card_alt => {55, 63, 71},
        border => {82, 93, 104},
        text => {236, 241, 245},
        muted => {170, 181, 190},
        accent => {255, 196, 60},
        good => {90, 220, 150},
        danger => {240, 105, 105},
        button => {58, 67, 76},
        button_active => {75, 87, 98}
    };
palette(midnight) ->
    #{
        bg => {16,24,35},surface => {18,28,41},card => {28,43,60},
        card_alt => {32,51,69},border => {59,80,101},text => {239,245,252},
        muted => {169,189,214},accent => {96,229,196},good => {108,232,164},
        danger => {255,149,147},button => {38,58,79},button_active => {48,72,98}
    };
palette(amber_terminal) ->
    #{
        bg => {14, 15, 15},
        surface => {22, 24, 24},
        card => {28, 31, 31},
        card_alt => {36, 39, 39},
        border => {105, 90, 45},
        text => {245, 229, 170},
        muted => {180, 158, 100},
        accent => {255, 174, 48},
        good => {125, 240, 145},
        danger => {255, 95, 95},
        button => {38, 40, 40},
        button_active => {70, 58, 30}
    };
palette(clean_light) ->
    #{
        bg => {244, 246, 248},
        surface => {255, 255, 255},
        card => {255, 255, 255},
        card_alt => {246, 248, 250},
        border => {205, 213, 221},
        text => {24, 31, 38},
        muted => {86, 99, 112},
        accent => {220, 145, 20},
        good => {20, 145, 90},
        danger => {200, 65, 65},
        button => {235, 239, 243},
        button_active => {220, 229, 238}
    }.
