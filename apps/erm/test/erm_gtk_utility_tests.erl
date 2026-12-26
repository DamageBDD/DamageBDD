%% Exercise the shared GTKGS APIs with no display, IPFS daemon or desktop.
-module(erm_gtk_utility_tests).
-include_lib("eunit/include/eunit.hrl").

utility_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun({_, Dir}) -> [
        ?_test(config_editor(filename:join(Dir, "sys.config"))),
        ?_test(log_viewer(filename:join(Dir, "example.log"))),
        ?_test(launcher())
    ] end}.

setup() ->
    Dir = filename:join(os:getenv("TMPDIR", "/tmp"),
        "erm-gtk-test-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    ok = file:make_dir(Dir),
    {ok, Sup} = gtknode4_sup:start_link(#{mode => fake, backend => erm_games_ui_fake}),
    unlink(Sup),
    ok = gtknode4:await_ready(1000),
    {Sup, Dir}.

cleanup({Sup, Dir}) ->
    erm_config:close(),
    erm_launcher:close(),
    erm_logview:close(),
    gen_server:stop(Sup),
    file:del_dir_r(Dir).

widget(Module, Name) ->
    gen_server:call(gtkgs:server(), {read, whereis(Module), Name, id}).

click(Module, Name) -> gtkgs:inject(widget(Module, Name), clicked, #{}).

await(Ref, Property, Value) -> await(Ref, Property, Value, 150).
await(Ref, Property, Value, Left) ->
    case gtkgs:read(Ref, Property) of
        Value -> ok;
        _ when Left > 0 -> timer:sleep(10), await(Ref, Property, Value, Left - 1);
        Other -> ?assertEqual(Value, Other)
    end.

config_editor(Path) ->
    Original = <<"[{erm,[{enabled,false}]}, {damage,#{port=>8080}}, \"extra.config\"].\n">>,
    ok = file:write_file(Path, Original),
    {ok, _} = erm_config:start([{file, Path}]),
    Editor = widget(erm_config, config_editor),
    ok = gtkgs:inject(widget(erm_config, config_apps), selection_changed, #{index => 1}),
    await(Editor, text, <<"{erm,[{enabled,false}]}.">>),
    ok = gtkgs:config(Editor, {text, <<"{erm,[{enabled,true}]}.">>}),
    ok = click(erm_config, config_save),
    await(widget(erm_config, config_status), label, <<"Saved.">>),
    [Backup] = filelib:wildcard(Path ++ ".*.bak"),
    ?assertEqual({ok, Original}, file:read_file(Backup)),
    Data = [{erm,[{enabled,true}]}, {damage,[{port,8080}]}, "extra.config"],
    ?assertEqual({ok, Data}, erm_config:load(Path)),
    ok = gtkgs:config(Editor, {text, <<"broken(.">>}),
    ok = click(erm_config, config_save),
    await(widget(erm_config, config_status), label, <<"Invalid term on line 1.">>),
    ?assertEqual({ok, Data}, erm_config:load(Path)),
    ok = erm_config:close().

log_viewer(Path) ->
    ok = file:write_file(Path, binary:copy(<<"a">>, 70000)),
    ok = erm_logview:open(Path),
    Text = widget(erm_logview, log_text),
    ?assertEqual(65536, byte_size(gtkgs:read(Text, text))),
    ok = click(erm_logview, log_clear),
    await(Text, text, <<>>),
    ok = file:write_file(Path, <<"next">>, [append]),
    ok = click(erm_logview, log_follow),
    await(Text, text, <<"next">>),
    ok = file:write_file(Path, <<"short">>),
    await(Text, text, <<"short">>),
    ok = file:rename(Path, Path ++ ".old"),
    ok = file:write_file(Path, <<"moved">>),
    await(Text, text, <<"moved">>),
    ok = click(erm_logview, log_follow),
    await(widget(erm_logview, log_follow), label, <<"Follow">>),
    %% A renderer with no selection getter must never publish the whole log.
    ok = click(erm_logview, log_save),
    await(widget(erm_logview, log_status), label,
        <<"Cannot read the selection. Update the GTK renderer.">>),
    ok = erm_logview:close().

launcher() ->
    {ok, _} = erm_launcher:show(),
    ok = erm_launcher:show(),
    Entry = widget(erm_launcher, launcher_search),
    Buttons = gtkgs:read(widget(erm_launcher, launcher_list), children),
    [Chat] = [B || B <- Buttons, gtkgs:read(B, label) =:= <<"ECAI Chat">>],
    [Workbench] = [B || B <- Buttons, gtkgs:read(B, label) =:= <<"ECAI Workbench">>],
    [Lab] = [B || B <- Buttons, gtkgs:read(B, label) =:= <<"ECAI Robotics Lab">>],
    ok = gtkgs:inject(Entry, changed, #{text => <<"Apitor">>}),
    await(Workbench, shown, false),
    await(Lab, shown, true),
    ok = gtkgs:inject(Entry, changed, #{text => <<"WoRk">>}),
    await(Lab, shown, false),
    await(Chat, shown, false),
    await(Workbench, shown, true),
    ok = gtkgs:inject(Entry, changed, #{text => <<>>}),
    await(Chat, shown, true),
    ok = erm_launcher:close().
