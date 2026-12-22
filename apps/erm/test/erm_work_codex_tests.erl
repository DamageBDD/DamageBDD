%% Real Git commits and native Workbench ledger. No external model is used.
-module(erm_work_codex_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_codex,[open/2,check/1,submit/1,reset/1,browse/3]).
-import(erm_work_git,[git/2]).
-define(SOURCE, <<"apps/erm/example.txt">>).
-define(CLI, <<"apps/erm/bin/cli">>).
-define(SECRET, <<"apps/erm/hidden">>).
-define(NEW, <<"apps/erm/new file.txt">>).
-define(ASSET, <<"apps/erm/asset.bin">>).

staging_test_() ->
    [{Title,{timeout,30,fun() -> fixture(Test) end}} || {Title,Test} <- [
        {"filtered private snapshots and persistent edits",fun isolation/1},
        {"read only filtered, pinned source and page UTF-8 candidates",fun browsing/1},
        {"queue exact additions, removals and edits once",fun queue/1},
        {"quarantine interrupted scratch and restore current candidate",fun quarantine/1},
        {"revision is explicit and invalidates prior check evidence",fun revise/1},
        {"stale token or revoked trust never publishes",fun revoke/1},
        {"reject links, secrets and untracked paths outside scope",fun invalid/1},
        {"only an explicit handoff of a failed download authorises a fresh Codex revision",fun browser/1}
    ]].

fixture(Fun) ->
    Tmp = <<"/tmp/erm stage ",(erm_work_os:key())/binary>>,
    Repo = filename:join(Tmp,<<"work">>),
    Settings = [{"HOME",Tmp},{"XDG_STATE_HOME",filename:join(Tmp,<<"state">>)},
        {"ERM_WORK_MODEL",false},{"ERM_WORK_DOWNLOADS",filename:join(Tmp,<<"Downloads">>)},
        %% The handoff needs a failed build even on a fully provisioned host.
        {"ERM_WORK_DEPS",filename:join(Tmp,<<"missing-deps">>)},
        {"ERM_WORK_ECAI",filename:join(Tmp,<<"fixture">>)}],
    Prev = [{K,os:getenv(K)} || {K,_} <- Settings],
    ok = erm_work_os:mkdir(Tmp),
    try
        lists:foreach(fun env/1,Settings),
        ok = file:make_dir(Repo),
        git(Repo,["init","-qb","main"]),
        git(Repo,["config","user.name","Workbench fixture"]),
        git(Repo,["config","user.email","demo@example.invalid"]),
        git(Repo,["config","commit.gpgsign","false"]),
        lists:foreach(fun({N,B}) ->
            Path = filename:join(Repo,N),
            ok = filelib:ensure_dir(Path),
            ok = file:write_file(Path,B)
        end,[{?SOURCE,<<"before\n">>},{?CLI,<<"run\n">>},
             {<<"apps/damage/example">>,<<"other">>},{?ASSET,<<0,255>>},
             {<<"apps/erm/.env">>,<<"exclude">>},{?SECRET,<<"-----BEGIN PRIVATE KEY-----\n">>},
             {<<"apps/erm/.gitignore">>,<<"new*.txt\n">>}]),
        ok = file:change_mode(filename:join(Repo,?CLI),8#755),
        git(Repo,["add","-f","apps"]),
        git(Repo,["commit","-qm","test base"]),
        Base = git(Repo,["rev-parse","HEAD"]),
        run(Repo,["trust",Repo]),
        Fun(Repo),
        ?assertEqual(Base,git(Repo,["rev-parse","HEAD"])),
        ?assertEqual(<<>>,git(Repo,["status","--porcelain"])),
        #{<<"items">>:=Items} = run(Repo,["status"]),
        lists:foreach(fun(#{<<"path">>:=Path}) ->
            ?assertEqual(Base,git(Path,["rev-parse","HEAD"])),
            ?assertEqual(<<>>,git(Path,["status","--porcelain"]))
        end,Items)
    after
        lists:foreach(fun env/1,Prev),
        file:del_dir_r(Tmp)
    end.

env({K,false}) -> os:unsetenv(K);
env({K,V}) -> os:putenv(K,unicode:characters_to_list(V)).

run(Repo,["trust"|_]=Args) ->
    {ok,#{<<"trusted">>:=Repo}=R} = erm_work:request(Args), R;
run(Repo,Args) ->
    {ok,R} = erm_work:request(["--repo",Repo|Args]), R.

session(R) ->
    #{<<"id">>:=Id} = run(R,["session","Same request"]),
    open(R,Id).

path(#{dir:=Dir},File) -> filename:join(Dir,File).
put_file(C,File,Bin) -> ok = file:write_file(path(C,File),Bin).
get_file(C,File) -> file:read_file(path(C,File)).
item(#{repo:=Repo,id:=Id}) ->
    erm_work_store:with(Repo,true,fun(S) -> erm_work_store:resolve(S,Id) end).

isolation(R) ->
    #{id:=Id,dir:=Root}=A = session(R),
    B = session(R),
    ?assertNotEqual(Root,maps:get(dir,B)),
    ?assertMatch({ok,<<"before\n">>},get_file(A,?SOURCE)),
    [?assertMatch({error,enoent},get_file(A,F)) ||
        F <- [<<"apps/erm/.env">>,?SECRET,<<"apps/damage/example">>,<<".git">>,<<"apps/erm/.gitignore">>]],
    ?assertMatch(#{<<"status">>:=<<"unchanged">>},submit(A)),
    put_file(A,?SOURCE,<<"private\n">>),
    ?assertEqual(ok,check(A)),
    ?assertEqual({ok,<<"private\n">>},get_file(open(R,Id),?SOURCE)),
    ?assertEqual({ok,<<"before\n">>},get_file(B,?SOURCE)).

browsing(R) ->
    C = session(R),
    List = <<"erm_list_files">>, Read = <<"erm_read_file">>,
    #{paths:=Paths,next_offset:=null} = browse(C,List,#{}),
    ?assertEqual(lists:sort([?SOURCE,?CLI,?ASSET]),Paths),
    ?assertMatch(#{paths:=[?SOURCE]},browse(C,List,#{<<"filter">>=><<"example">>})),
    ?assertThrow({work_error,_},browse(C,List,#{<<"offset">>=>-1})),
    Prefix = binary:copy(<<"a">>,16383),
    Body = <<Prefix/binary,16#20AC/utf8,"\n">>,
    put_file(C,?SOURCE,Body),
    put_file(C,?NEW,<<"added\n">>),
    ok = file:delete(path(C,?CLI)),
    File = #{<<"path">>=>?SOURCE},
    ?assertMatch(#{text:=<<"before\n">>},browse(C,Read,File)),
    [?assertThrow({work_error,_},browse(C,Read,#{<<"path">>=>N})) ||
        N <- [?NEW,?SECRET,?ASSET,<<"apps/erm/.env">>,<<"apps/damage/example">>,
              <<"apps/erm/../damage/example">>,path(C,?SOURCE)]],
    #{<<"status">>:=<<"verification_queued">>} = submit(C),
    ?assertMatch(#{text:=<<"added\n">>},browse(C,Read,#{<<"path">>=>?NEW})),
    ?assertThrow({work_error,_},browse(C,Read,#{<<"path">>=>?CLI})),
    ?assertThrow({work_error,_},browse(C,Read,#{<<"path">>=>?SECRET})),
    #{text:=Prefix,next_offset:=Next} = browse(C,Read,File),
    ?assertEqual(byte_size(Prefix),Next),
    #{text:=Tail,next_offset:=null} = browse(C,Read,File#{<<"offset">>=>Next}),
    ?assertEqual(Body,<<Prefix/binary,Tail/binary>>).

queue(R) ->
    C = session(R),
    put_file(C,?SOURCE,<<"changed\n">>),
    put_file(C,?NEW,<<"added\n">>),
    ok = file:delete(path(C,?CLI)),
    #{<<"status">>:=<<"verification_queued">>,<<"changed">>:=Paths} = submit(C),
    ?assertEqual(lists:sort([?NEW,?SOURCE,?CLI]),lists:sort(Paths)),
    ?assertMatch(#{<<"status">>:=<<"unchanged">>},submit(C)),
    ?assertEqual(ok,check(C)),
    #{<<"candidate">>:=Candidate} = item(C),
    ?assertEqual(<<"added">>,git(R,["show",<<Candidate/binary,":",(?NEW)/binary>>])),
    ?assertEqual(<<"-----BEGIN PRIVATE KEY-----">>,git(R,["show",<<Candidate/binary,":",(?SECRET)/binary>>])),
    #{<<"verification">>:=[_]} = run(R,["status"]),
    erm_work_auto:once(R,<<"check">>),
    ?assertMatch(#{<<"state">>:=<<"checked">>},item(C)).

quarantine(R) ->
    #{id:=Id}=C = session(R),
    put_file(C,?SOURCE,<<"cancelled\n">>),
    ok = reset(C),
    ?assertEqual({ok,<<"before\n">>},get_file(C,?SOURCE)),
    put_file(C,?NEW,<<"keep\n">>),
    put_file(C,?SOURCE,<<"good\n">>),
    ok = file:delete(path(C,?CLI)),
    #{<<"status">>:=<<"verification_queued">>} = submit(C),
    put_file(C,?SOURCE,<<"cancelled again\n">>),
    ok = file:make_dir(path(C,<<".codex">>)),
    ?assertThrow({work_error,_},check(C)),
    ok = reset(open(R,Id)),
    ?assertEqual(ok,check(C)),
    ?assertEqual({ok,<<"good\n">>},get_file(C,?SOURCE)),
    ?assertEqual({ok,<<"keep\n">>},get_file(C,?NEW)),
    ?assertEqual({error,enoent},get_file(C,?CLI)),
    ?assertEqual({error,enoent},get_file(C,?SECRET)),
    ?assertMatch(#{<<"status">>:=<<"unchanged">>},submit(C)).

revise(R) ->
    #{id:=Id}=C = session(R),
    put_file(C,?SOURCE,<<"first\n">>),
    #{<<"status">>:=<<"verification_queued">>} = submit(C),
    put_file(C,?SOURCE,<<"second\n">>),
    ?assertMatch(#{<<"status">>:=<<"held">>},submit(C#{revise=>true})),
    erm_work_auto:once(R,<<"check">>),
    #{<<"candidate">>:=Old,<<"preview">>:=Old} = item(C),
    put_file(C,?SOURCE,<<"before\n">>),
    ?assertMatch(#{<<"status">>:=<<"held">>},submit(C#{revise=>true})),
    ?assertMatch(#{<<"candidate">>:=Old,<<"preview">>:=Old},item(C)),
    put_file(C,?SOURCE,<<"second\n">>),
    ?assertMatch(#{<<"status">>:=<<"held">>},submit(C)),
    #{<<"status">>:=<<"verification_queued">>} = submit((open(R,Id))#{revise=>true}),
    #{<<"candidate">>:=New,<<"preview">>:=null,<<"profile">>:=null,<<"auto_log">>:=null} = item(C),
    ?assertNotEqual(Old,New),
    ?assertEqual(Old,git(R,["rev-parse",<<"refs/erm/candidate/",Id/binary,"/",Old/binary>>])),
    ?assertEqual(<<"second">>,git(R,["show",<<New/binary,":",(?SOURCE)/binary>>])).

revoke(R) ->
    #{id:=Id} = C = session(R),
    put_file(C,?SOURCE,<<"ignore\n">>),
    run(R,["export",Id]),
    ?assertThrow({work_error,_},browse(C,<<"erm_list_files">>,#{})),
    ?assertThrow({work_error,_},check(C)),
    ?assertThrow({work_error,_},submit(C)),
    D = open(R,Id),
    ?assertNotEqual(maps:get(dir,C),maps:get(dir,D)),
    ok = erm_work_trust:forget(R),
    ?assertThrow({work_error,_},browse(D,<<"erm_read_file">>,#{<<"path">>=>?SOURCE})),
    ?assertThrow({work_error,_},check(D)),
    ?assertThrow({work_error,_},submit(D)),
    run(R,["trust",R]),
    ?assertEqual(null,maps:get(<<"candidate">>,item(D))).

invalid(R) ->
    C = session(R),
    Target = filename:join(R,?SOURCE),
    ok = file:make_symlink(Target,path(C,?NEW)),
    ?assertMatch(#{<<"status">>:=<<"held">>},submit(C)),
    ok = file:delete(path(C,?NEW)),
    ok = file:make_link(Target,path(C,?NEW)),
    ?assertMatch(#{<<"status">>:=<<"held">>},submit(C)),
    ok = file:delete(path(C,?NEW)),
    lists:foreach(fun({F,Bytes}) ->
        put_file(C,F,Bytes),
        ?assertMatch(#{<<"status">>:=<<"held">>},submit(C)),
        ok = file:delete(path(C,F))
    end,[{<<"root.txt">>,<<"out\n">>},{?SECRET,<<"replace hidden\n">>},
         {?NEW,<<"-----BEGIN PRIVATE KEY-----\n">>},{?NEW,<<0>>}]),
    ?assertMatch(#{<<"state">>:=<<"exported">>,<<"candidate">>:=null},item(C)).

browser(R) ->
    #{id:=Id,base:=Base,token:=T}=C = session(R),
    Dir = erm_work_watch:directory(),
    ok = file:make_dir(Dir),
    Patch = <<"X-ERM-Export: ",T/binary,"\nX-ERM-Base: ",Base/binary,"\n\n"
              "diff --git a/apps/erm/example.txt b/apps/erm/example.txt\n"
              "--- a/apps/erm/example.txt\n+++ b/apps/erm/example.txt\n"
              "@@ -1 +1 @@\n-before\n+browser\n">>,
    ok = file:write_file(filename:join(Dir,<<"reply.patch">>),Patch),
    erm_work_auto:once(R,<<"check">>),
    ?assertMatch(#{<<"state">>:=<<"checked">>},item(C)),
    ?assertThrow({work_error,_},open(R,Id)),
    ?assertThrow({work_error,_},submit(C#{revise=>true})),
    ?assertMatch({error,<<"Expected an absolute dependency directory without links",_/binary>>},
                 erm_work:request(["--repo",R,"verify",Id])),
    #{<<"items">>:=[#{<<"candidate">>:=Old,<<"actions">>:=Actions,
                      <<"state">>:=<<"review">>,<<"profile">>:=null}=Failed]} = run(R,["status"]),
    ?assert(lists:member(<<"report">>,Actions)),
    {ok,#{<<"report_text">>:=Text,<<"item">>:=#{<<"id">>:=Id,<<"token">>:=Next,
            <<"candidate">>:=Old,<<"state">>:=<<"review">>}=Bound}} =
        erm_work:perform(R,<<"report">>,Failed#{<<"detail">>:=?SECRET}),
    ?assertNotEqual(nomatch,binary:match(Text,Old)),
    ?assertEqual(nomatch,binary:match(Text,T)),
    ?assertNotEqual(T,Next),
    ?assertThrow({work_error,_},submit(C#{revise=>true})),
    ?assertMatch({error,_},erm_work:perform(R,<<"report">>,Failed)),
    #{token:=Next} = New = open(R,Id),
    ?assertEqual({ok,<<"browser\n">>},get_file(New,?SOURCE)),
    ?assertMatch(#{<<"status">>:=<<"unchanged">>},submit(New#{revise=>true})),
    put_file(New,?SOURCE,<<"repaired\n">>),
    ?assertMatch(#{<<"status">>:=<<"held">>},submit(New)),
    Stale = maps:with([<<"id">>,<<"token">>,<<"updated">>],Failed),
    ?assertMatch(#{<<"status">>:=<<"held">>},submit(New#{revise=>true,expected_report=>Stale})),
    #{<<"candidate">>:=Old,<<"state">>:=<<"review">>} = item(New),
    Expected = maps:with([<<"id">>,<<"token">>,<<"candidate">>,<<"updated">>,<<"repository">>],Bound),
    #{<<"status">>:=<<"verification_queued">>} = submit(New#{revise=>true,expected_report=>Expected}),
    #{<<"items">>:=[#{<<"candidate">>:=Fixed}=Queued]} = run(R,["status"]),
    ?assertNotEqual(Old,Fixed),
    ?assertEqual(<<"repaired">>,git(R,["show",<<Fixed/binary,":",(?SOURCE)/binary>>])),
    {ok,#{<<"state">>:=<<"review">>,<<"candidate">>:=Fixed}} = erm_work:perform(R,<<"abort">>,Queued),
    run(R,["retry",Id]),
    ?assertMatch({error,_},erm_work:perform(R,<<"abort">>,Queued)),
    #{<<"state">>:=<<"review">>,<<"auto_error">>:=<<"Verification aborted">>} = run(R,["abort",Id]),
    ?assertEqual(Base,git(R,["rev-parse","main"])).
