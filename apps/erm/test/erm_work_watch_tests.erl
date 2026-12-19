-module(erm_work_watch_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").
-import(erm_work_watch,[scan/2,once/2,filename_token/1,directory/0]).

fixture(Fun) ->
    Root = <<"/tmp/erm-watch-", (erm_work_os:key())/binary>>,
    ok = erm_work_os:mkdir(Root),
    Names = ["ERM_WORK_SCAN_LIMIT","ERM_WORK_SCAN_MIB","ERM_WORK_DOWNLOADS","ERM_WORK_POLL_MS",
             "XDG_DOWNLOAD_DIR","XDG_CONFIG_HOME","HOME"],
    Env = [{K,os:getenv(K)} || K <- Names],
    try
        lists:foreach(fun os:unsetenv/1,Names),
        os:putenv("HOME",binary_to_list(Root)),
        Fun(Root)
    after
        lists:foreach(fun({K,false}) -> os:unsetenv(K); ({K,V}) -> os:putenv(K,V) end,Env),
        file:del_dir_r(Root)
    end.

names_test() ->
    Token = <<"123456789abcdef0123456789abcdef0">>,
    Prefix = <<"erm-",Token/binary>>,
    lists:foreach(fun(Extension) ->
        ?assertEqual({ok,Token},filename_token(<<Prefix/binary,Extension/binary>>))
    end, [<<".patch">>,<<" (1).patch">>,<<"(12).DIFF">>,<<" (91).PaTcH">>]),
    lists:foreach(fun(Bad) ->
        ?assertEqual(invalid,filename_token(Bad))
    end, [<<"erm-123456789.patch">>,<<"erm-ABCDEF12345678901234567890123456.patch">>,
          <<Prefix/binary,".patch.part">>,<<Prefix/binary,"-extra.patch">>,
          <<Prefix/binary," (no).diff">>,<<"erm-123456789abcdefg0123456789abcdef.patch">>]),
    ?assertEqual(none,filename_token(<<"erm-work-native.patch">>)),
    ?assertEqual(none,filename_token(<<"reply.DIFF">>)).

directory_test() ->
    fixture(fun(R) ->
        ?assertEqual(<<R/binary,"/Downloads">>,directory()),
        ok = file:make_dir(<<R/binary,"/.config">>),
        ok = file:write_file(<<R/binary,"/.config/user-dirs.dirs">>,
                            <<"# user configuration\nXDG_DOWNLOAD_DIR=\"$HOME/Downloaded patches\"\n">>),
        ?assertEqual(<<R/binary,"/Downloaded patches">>,directory()),
        os:putenv("XDG_DOWNLOAD_DIR","$HOME/Personal"),
        ?assertEqual(<<R/binary,"/Personal">>,directory()),
        os:putenv("ERM_WORK_DOWNLOADS","/tmp/other"),
        ?assertEqual(<<"/tmp/other">>,directory()),
        os:putenv("ERM_WORK_DOWNLOADS","relative"),
        ?assertThrow({work_error,_},directory())
    end).

stable_test() ->
    fixture(fun(R) ->
        N = <<"reply (1).PATCH">>, P = filename:join(R,N),
        ok = file:write_file(P,<<"one">>),
        {[],S1} = scan(R,#{}),
        %% A second writer can change bytes in place within the same clock tick.
        ok = file:write_file(P,<<"two">>),
        {[],S2} = scan(R,S1),
        {[Entry],S3} = scan(R,S2),
        ?assertEqual(#{path=>P,name=>N,data=><<"two">>,digest=>erm_work_os:digest(<<"two">>)},Entry),
        {[],S4} = scan(R,S3),
        ok = file:write_file(P,<<"fix">>),
        {[],S4a} = scan(R,S4),
        {[#{data:=<<"fix">>}],S4b} = scan(R,S4a),
        ok = file:write_file(<<R/binary,"/incoming">>,<<"new">>),
        ok = file:rename(<<R/binary,"/incoming">>,P),
        {[],S5} = scan(R,S4b),
        {[#{data:=<<"new">>}],S6} = scan(R,S5),
        {[],_} = scan(R,S6),
        ?assertEqual({ok,<<"new">>},file:read_file(P))
    end).

ignore_unsafe_test() ->
    fixture(fun(R) ->
        {[],#{}} = scan(<<R/binary,"/missing">>,#{}),
        [ok=file:write_file(filename:join(R,N),<<"waiting">>) ||
            N <- ["draft.patch.part","x.diff.crdownload",".hidden.diff","incomplete.part.patch",
                  "plain.txt","waiting.DIFF","waiting.DIFF.part","bad\nname.patch","draft.tmp.patch"]],
        ok = file:make_dir(<<R/binary,"/sub.patch">>),
        ok = file:write_file(<<R/binary,"/empty.diff">>,<<>>),
        ok = file:make_symlink(<<R/binary,"/plain.txt">>,<<R/binary,"/link.patch">>),
        ok = file:make_symlink(R,<<R/binary,"/alias">>),
        ok = file:write_file(<<R/binary,"/huge.patch">>,<<>>),
        {ok,File} = file:open(<<R/binary,"/huge.patch">>,[write,raw,binary]),
        ok = file:pwrite(File,16 bsl 20,<<0>>), ok = file:close(File),
        {[],S1} = scan(R,#{}),
        {[],S2} = scan(R,S1),
        ok = file:delete(<<R/binary,"/waiting.DIFF.part">>),
        {[],S3} = scan(R,S2),
        {[#{name:=<<"waiting.DIFF">>}],_} = scan(R,S3),
        ?assertEqual({[],#{}},scan(<<R/binary,"/alias">>,S3)),
        ?assertMatch({ok,#file_info{type=symlink}},file:read_link_info(<<R/binary,"/link.patch">>))
    end).

once_test() ->
    fixture(fun(R) ->
        os:putenv("ERM_WORK_SCAN_LIMIT","1"),
        [ok=file:write_file(filename:join(R,Name),<<"test">>) ||
            Name <- ["a.diff","b.patch","c.PATCH"]],
        %% Change a later entry between the two passes. It must be skipped.
        Names = once(R,fun([#{name:=Name}]) ->
            case Name of
                <<"a.diff">> -> ok = file:write_file(<<R/binary,"/b.patch">>,<<"edit">>);
                _ -> ok
            end,
            Name
        end),
        ?assertEqual([<<"a.diff">>,<<"c.PATCH">>],Names),
        ?assertEqual([],once(<<R/binary,"/absent">>,fun(_) -> error(unexpected) end))
    end).

interval_test() ->
    fixture(fun(_) ->
        ?assertEqual(350,erm_work_watch:interval()),
        [begin
             os:putenv("ERM_WORK_POLL_MS",Input),
             ?assertEqual(Expected,erm_work_watch:interval())
         end || {Input,Expected} <- [{"200",200},{"5000",5000},{"199",350},
                                    {"5001",350},{"oops",350}]]
    end).

backlog(R) ->
    os:putenv("ERM_WORK_SCAN_LIMIT","1"),
    [begin
        P = filename:join(R,<<"a-",(integer_to_binary(I))/binary,".patch">>),
        ok = file:write_file(P,<<"old">>),
        ok = file:write_file_info(P,#file_info{mtime=1000000000},[{time,posix}])
     end || I <- lists:seq(1,80)].

startup_recent_test() ->
    fixture(fun(R) ->
        backlog(R),
        ok = file:write_file(<<R/binary,"/z.patch">>,<<"recent">>),
        {[],S1} = scan(R,#{}),
        {[#{name:= <<"z.patch">>}],_} = scan(R,S1)
    end).

full_confirmation_batch_test() ->
    fixture(fun(R) ->
        backlog(R),
        {[],S1} = scan(R,#{}),
        P = <<R/binary,"/z.patch">>,
        ok = file:write_file(<<P/binary,".crdownload">>,<<"first download">>),
        ok = file:rename(<<P/binary,".crdownload">>,P),
        %% Confirmation of the old file takes the only slot in this poll.
        {[#{data:= <<"old">>}],S2} = scan(R,S1),
        {[],S3} = scan(R,S2),
        {[#{name:= <<"z.patch">>,data:= <<"first download">>}],S4} = scan(R,S3),
        {[],S5} = scan(R,S4),
        {[#{data:= <<"old">>}],_} = scan(R,S5)
    end).

finished_placeholder_test() ->
    fixture(fun(R) ->
        backlog(R),
        P = <<R/binary,"/z.patch">>,
        ok = file:write_file(P,<<>>),
        {[],S1} = scan(R,#{}),
        ok = file:write_file(<<P/binary,".part">>,<<"browser">>),
        ok = file:write_file(P,<<"incomplete">>),
        {[#{data:= <<"old">>}],S2} = scan(R,S1),
        {[],S3} = scan(R,S2),
        ok = file:write_file(P,<<"ready">>),
        ok = file:delete(<<P/binary,".part">>),
        {[#{data:= <<"old">>}],S4} = scan(R,S3),
        {[],S5} = scan(R,S4),
        {[#{name:= <<"z.patch">>,data:= <<"ready">>}],_} = scan(R,S5)
    end).

large_directory_test_() ->
    {timeout,30,fun() ->
        fixture(fun(R) ->
            os:putenv("ERM_WORK_SCAN_LIMIT","128"),
            Names = [<<(integer_to_binary(I))/binary,".diff">> || I <- lists:seq(1,1027)],
            [ok=file:write_file(filename:join(R,N),N) || N <- Names],
            {Found,_} = lists:foldl(fun(_, {All,State}) ->
                {Entries,Next} = scan(R,State),
                ?assert(length(Entries) =< 128),
                {[N || #{name:=N} <- Entries] ++ All,Next}
            end,{[],#{}},lists:seq(1,22)),
            ?assertEqual(lists:sort(Names),lists:sort(Found))
        end)
    end}.
