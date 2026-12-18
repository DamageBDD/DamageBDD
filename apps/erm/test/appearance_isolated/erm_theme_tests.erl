-module(erm_theme_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

-ifdef(ERM_APPEARANCE_ISOLATED).
isolated(Fun) ->
    Old = os:getenv("XDG_CONFIG_HOME"),
    Path = filename:join(os:getenv("HOME"),"cfg-" ++ integer_to_list(erlang:unique_integer([positive]))),
    true = os:putenv("XDG_CONFIG_HOME",Path),
    try Fun() after true = os:putenv("XDG_CONFIG_HOME",Old) end.

preferences_test() ->
    isolated(fun() ->
        D = erm_theme:defaults(),
        ?assertEqual(D,erm_theme:settings()),
        ?assertEqual({32,37,41},erm_theme:color(bg,damage_dark)),
        ?assertEqual(<<"#202529">>,erm_theme:render("{{bg}}",D)),
        S = D#{accent := mint,font := mono,scale := 120},
        ok = erm_theme:save(S),
        ?assertEqual({ok,S},erm_theme:read()),
        {ok,#file_info{mode = Mode}} = file:read_file_info(erm_theme:path()),
        ?assertEqual(8#600,Mode band 8#777),
        ok = erm_theme:set_current(clean_light),
        ?assertEqual(S#{theme := clean_light},erm_theme:settings()),
        ?assertEqual({96,229,196},erm_theme:color(accent,clean_light)),
        ?assertEqual(<<"18px">>,erm_theme:render("{{15px}}",S)),
        ?assertMatch({error,{unknown_theme,_}},erm_theme:set_current(unknown)),
        [begin
             ?assertEqual({error,invalid_appearance},erm_theme:save(Bad)),
             ?assertEqual(S#{theme := clean_light},erm_theme:settings())
         end || Bad <- [#{},S#{accent := <<";background:red;">>},S#{theme := <<1>>},
                         S#{font := "bad"},S#{scale := 300},S#{css => bad}]]
    end).

invalid_file_test() ->
    isolated(fun() ->
        P = erm_theme:path(),
        D = erm_theme:defaults(),
        ok = erm_theme:save(D),
        [begin
            ok = file:write_file(P,B),
            ?assertEqual({error,invalid_appearance},erm_theme:read()),
            ?assertEqual(D,erm_theme:settings())
         end || B <- [<<"broken">>,json:encode(D#{version => 2}),
                      json:encode(D#{version => 1,theme := <<"untrusted-theme-999">>}),
                      json:encode(D#{version => 1,font := <<"foo;color:red">>}),binary:copy(<<"1">>,5000)]],
        ok = erm_theme:save(D),
        ok = file:rename(P,P ++ ".orig"),
        ok = file:make_symlink(P ++ ".orig",P),
        ?assertEqual({error,unsafe_path},erm_theme:save(D#{theme := midnight}))
    end).

legacy_selection_test() ->
    isolated(fun() ->
        persistent_term:put({erm,theme},amber_terminal),
        try
            ?assertEqual(amber_terminal,erm_theme:current()),
            ok = erm_theme:set_current(clean_light),
            ?assertEqual(clean_light,erm_theme:current())
        after persistent_term:erase({erm,theme}) end
    end).

sheets_test_() ->
    {timeout,15,fun() ->
        FileSheets = [begin {ok,B} = file:read_file(F), B end ||
                      F <- ["priv/erm_gym/gym.css","priv/menu.css","priv/portal.css"]],
        Sheets = [erm_appearance:base_css(),erm_shop_ui:css()|FileSheets],
        [begin
             S = #{theme => Theme,accent => Accent,font => Font,scale => Scale},
             [begin
                  Css = erm_theme:render(T,S),
                  ?assertEqual(nomatch,binary:match(Css,<<"{{">>)),
                  ?assertEqual(nomatch,binary:match(Css,<<"}}">>)),
                  ?assert(byte_size(Css) < 262144)
              end || T <- Sheets],
             Preview = iolist_to_binary(erm_appearance:preview_css(S)),
             ?assertEqual(nomatch,binary:match(Preview,<<"{{">>))
         end || Theme <- erm_theme:names(),Accent <- erm_theme:options(accent),
                Font <- erm_theme:options(font),Scale <- erm_theme:options(scale)]
    end}.

contrast_test() ->
    Pairs = [{text,bg},{text,surface},{text,card},{muted,card},{muted,input},{muted,bg},
             {accent_text,surface},{accent_text,card},{accent_text,tint},{on_accent,accent},
             {on_accent,accent_hover},{good,card},{warning,warning_tint},{danger,danger_tint},
             {hero_text,hero_alt},{hero_accent,hero_alt},{hero_muted,hero_alt}],
    [begin
         S = (erm_theme:defaults())#{theme := Theme,accent := Accent},
         A = luminance(FG,S),
         B = luminance(BG,S),
         Ratio = (max(A,B)+0.05)/(min(A,B)+0.05),
         case Ratio >= 4.5 of
             true -> ok;
             false -> error({insufficient_contrast,Theme,Accent,FG,BG,Ratio})
         end
     end || Theme <- erm_theme:names(),Accent <- erm_theme:options(accent),{FG,BG} <- Pairs].

luminance(Key,S) ->
    <<"#",Hex/binary>> = erm_theme:render(["{{",atom_to_list(Key),"}}"],S),
    <<R,G,B>> = binary:decode_hex(Hex),
    0.2126*linear(R/255) + 0.7152*linear(G/255) + 0.0722*linear(B/255).
linear(V) when V =< 0.04045 -> V/12.92;
linear(V) -> math:pow((V+0.055)/1.055,2.4).
-endif.
