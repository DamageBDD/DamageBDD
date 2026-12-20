-module(erm_ui_tests).
-include_lib("eunit/include/eunit.hrl").

font_descriptors_test() ->
    ?assertMatch(#{family := mono, size := 10},
                 maps:get(body, maps:get(fonts, erm_theme:get(amber_terminal)))),
    ?assertMatch(#{weight := bold, family := _, size := _}, erm_theme:font(title, midnight)).

themed_controls_test() ->
    {ok, Sup} = gtknode4_sup:start_link(#{mode => fake, backend => erm_games_ui_fake}),
    unlink(Sup),
    try
        ok = gtknode4:await_ready(1000),
        Window = gtkgs:create(window, gtkgs:server(), [{width, 360}]),
        ok = erm_ui:apply_root(Window),
        Root = erm_ui:panel(Window, root),
        Card = erm_ui:card(Root),
        Title = erm_ui:title(Card, <<"Résumé"/utf8>>),
        ok = erm_ui:add_expand(Card, Title, 6),
        ?assertEqual({error, wrong_parent}, erm_ui:add(Root, Title, 3)),
        ?assertMatch(#{wrap := true, expand := true, margin := 6}, gtkgs:read(Title, options)),
        ?assertEqual(<<"Résumé"/utf8>>, gtkgs:read(Title, label)),
        ?assertEqual(8, gtkgs:read(erm_ui:spacer(Card, 8), min_height)),
        ?assertMatch(#{size := 18}, erm_fonts:get_font(Window, 10, 18)),
        Button = erm_ui:touch_button(Card, {open, 7}, <<"Open">>),
        ok = erm_ui:paint_button(Button, true),
        ?assertEqual(44, gtkgs:read(Button, min_height)),
        ok = gtkgs:inject(Button, click, #{}),
        receive {gtkgs, _, click, {open, 7}, _} -> ok
        after 1000 -> error(missing_click) end,
        ok = erm_ui:paint_button(Button, false),
        ?assertMatch([#{name := <<"erm_ui">>}], gtkgs:stylesheets()),
        ok = gtkgs:destroy(Window)
    after
        gen_server:stop(Sup)
    end.
