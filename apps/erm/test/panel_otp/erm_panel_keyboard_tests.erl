-module(erm_panel_keyboard_tests).
-include_lib("eunit/include/eunit.hrl").
-define(K,erm_panel_keyboard).

preference_test() ->
    Base = os:getenv("TMPDIR","/tmp"),
    Tmp = filename:join(Base,"erm-kb-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    Path = filename:join(Tmp,"keyboard-auto"),
    try
        ?assert(?K:load(Path)),
        ok = ?K:save(Path,false),
        ?assertNot(?K:load(Path)),
        ok = ?K:save(Path,true),
        ?assert(?K:load(Path)),
        ok = file:write_file(Path,<<"off\ninvalid">>),
        ?assert(?K:load(Path)),
        Other = Path ++ ".old",
        ok = file:rename(Path,Other),
        ok = file:make_symlink(Other,Path),
        ?assertEqual({error,unsafe_path},?K:save(Path,false)),
        ?assertEqual({ok,<<"off\ninvalid">>},file:read_file(Other))
    after file:del_dir_r(Tmp) end.
