-module(erm_work_merge_memory_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_git, [git/2,oid/2,conflict_plan/5,verification_preview/6]).
-define(SCOPE, <<"apps/erm">>).
-define(PATH, <<"apps/erm/guide [one].md">>).
-define(ANSWER, <<"the approved combined answer\n">>).

replay_test_() ->
    {timeout,45,fun() -> erm_work_git:private_dir(<<"/tmp">>,fun run/1) end}.

%% Recreate an old conflict on newer commits. All three file inputs must
%% match even though both branches have acquired other changes.
run(Repo) ->
    git(Repo,["init","-qb","main"]),
    git(Repo,["config","user.name","Test"]),
    git(Repo,["config","user.email","test@example.invalid"]),
    git(Repo,["config","commit.gpgsign","false"]),
    File = filename:join(Repo,?PATH),
    ok = filelib:ensure_dir(File),
    Commit = fun(Text,Message) ->
        ok = file:write_file(File,Text),
        git(Repo,["add","apps"]),
        git(Repo,["commit","-qm",Message]),
        oid(Repo,<<"HEAD">>)
    end,
    Base = Commit(<<"base\n">>,"base"),
    git(Repo,["switch","-qc","candidate"]),
    Candidate = Commit(<<"incoming\n">>,"proposal"),
    git(Repo,["switch","-q","main"]),
    Main = Commit(<<"local\n">>,"left"),
    {Pin,[#{<<"clean">>:=false}]} = conflict_plan(Repo,Base,Main,Candidate,?SCOPE),
    H = erm_work_git:resolve_conflicts(Repo,Base,Main,Candidate,?SCOPE,Pin,
                                       #{?PATH=>?ANSWER},<<"first reviewed answer">>),
    Home = filename:join(erm_work_git:common(Repo),<<"erm-work">>),
    ok = erm_work_os:mkdir(Home),
    S0 = #{repo=>Repo,home=>Home,legacy=>none,items=>[],events=>[],
           exports=>[],learning=>[],inbox=>[]},
    premerge_example(Repo,S0,Base,Main,Candidate,H,Pin),
    I = item(Repo,<<"example">>,Base,Main,Candidate,H),
    {Store,Integrated} = erm_work_store:finish(S0,I),
    %% An outbox row without Git reachability is insufficient.
    ?assertMatch({Pin,[#{<<"clean">>:=false}]}, conflict_plan(Repo,Base,Main,Candidate,?SCOPE)),
    git(Repo,["merge","--ff-only",H]),
    Current = Commit(<<"local\n">>,"restore old input"),
    git(Repo,["switch","-qc","next",Base]),
    New = Commit(<<"incoming\n">>,"another proposal"),
    git(Repo,["switch","-qc","changed",Base]),
    Changed = Commit(<<"changed\n">>,"changed input"),
    git(Repo,["switch","-q","main"]),
    Read = fun() -> conflict_plan(Repo,Base,Current,New,?SCOPE) end,
    {Learned,[#{<<"clean">>:=true,<<"learned_from">>:=H,<<"proposed">>:=?ANSWER}]} = Read(),
    {Preview,Learned,#{?PATH:=?ANSWER}} =
        verification_preview(Repo,Base,Current,New,?SCOPE,<<"test learned answer">>),
    ?assertEqual(?ANSWER,erm_work_git:raw(Repo,["cat-file","blob",<<Preview/binary,":",?PATH/binary>>])),
    ?assertEqual(Current,oid(Repo,<<"main">>)),
    ?assertEqual({ok,<<"local\n">>},file:read_file(File)),
    ?assertMatch({_,[#{<<"clean">>:=false}]}, conflict_plan(Repo,Base,Current,Changed,?SCOPE)),
    [Job] = maps:get(learning,Store),
    ?assertEqual(erm_work_merge_memory:revision(Store),erm_work_merge_memory:revision(
        Store#{items:=[Integrated#{<<"state">>:=<<"completed">>}],
               learning:=[Job#{<<"receipt">>:=<<"acknowledged">>}]})),
    R = maps:get(<<"resolution">>,Integrated),
    lists:foreach(fun(S) ->
        erm_work_store:save(S),
        ?assertNotEqual(erm_work_merge_memory:revision(Store),erm_work_merge_memory:revision(S)),
        ?assertMatch({_,[#{<<"clean">>:=false}]},Read())
    end,[Store#{learning:=[]},
         Store#{items:=[Integrated#{<<"profile">>:=<<"check">>}]},
         Store#{items:=[Integrated#{<<"resolution">>:=R#{<<"verified">>:=false}}]},
         Store#{items:=[Integrated#{<<"resolution">>:=R#{<<"automatic">>=>true}}]},
         Store#{items:=[Integrated#{<<"resolution">>:=R#{<<"automatic_paths">>=>[?PATH]}}]}]),
    %% With different historical choices, neither answer can be replayed.
    {Manual,_} = Read(),
    ?assertThrow({work_error,_},erm_work_git:resolve_conflicts(Repo,Base,Current,New,
                                  ?SCOPE,Learned,#{?PATH=>?ANSWER},<<"expired">>)),
    Other = erm_work_git:resolve_conflicts(Repo,Base,Current,New,?SCOPE,Manual,
                    #{?PATH=><<"second reviewed answer\n">>},<<"other">>),
    git(Repo,["merge","--ff-only",Other]),
    Latest = Commit(<<"local\n">>,"same conflict again"),
    erm_work_store:finish(Store,item(Repo,<<"different">>,Base,Current,New,Other)),
    git(Repo,["switch","-qc","third",Base]),
    Third = Commit(<<"incoming\n">>,"third proposal"),
    git(Repo,["switch","-q","main"]),
    ?assertMatch({_,[#{<<"clean">>:=false}]},conflict_plan(Repo,Base,Latest,Third,?SCOPE)).

%% An accepted preview may teach an exact match before it reaches main.
%% It cannot teach across different inputs or promote an automated guess.
premerge_example(Repo,S,Base,Main,Candidate,H,Pin) ->
    Id = erm_work_os:key(),
    Raw = item(Repo,Id,Base,Main,Candidate,H),
    R = (maps:get(<<"resolution">>,Raw))#{<<"queued">>=>false,
             <<"input">>=>erm_work_resolution:identity(Raw)},
    A = Raw#{<<"integration">>:=null,<<"state">>=><<"accepted">>,<<"resolution">>:=R},
    Read = fun(I) ->
        erm_work_store:save(S#{items:=[I]}),
        conflict_plan(Repo,Base,Main,Candidate,?SCOPE)
    end,
    ?assertMatch({Pin,[#{<<"clean">>:=false}]},Read(A)),
    erm_work_store:ref(S,A,<<"preview">>,H),
    {Learned,[#{<<"clean">>:=true,<<"learned_from">>:=H,<<"proposed">>:=?ANSWER}]} = Read(A),
    ?assertNotEqual(Pin,Learned),
    ?assertEqual(Main,oid(Repo,<<"HEAD">>)),
    ?assertMatch({Learned,[_]},Read(A#{<<"state">>:=<<"queued">>})),
    lists:foreach(fun(I) ->
        ?assertMatch({Pin,[#{<<"clean">>:=false}]},Read(I))
    end,[A#{<<"resolution">>:=R#{<<"verified">>:=false}},
         A#{<<"resolution">>:=R#{<<"automatic">>=>true}},
         A#{<<"resolution">>:=R#{<<"queued">>:=true}},
         A#{<<"resolution">>:=R#{<<"input">>:=<<"stale">>}},
         A#{<<"state">>:=<<"verified">>},A#{<<"eunit_scope">>:=null}]),
    erm_work_store:save(S).

item(Repo,Id,B,M,C,H) ->
    #{<<"id">>=>Id,<<"profile">>=><<"eunit">>,<<"scope">>=>?SCOPE,<<"eunit_scope">>=>?SCOPE,
      <<"base">>=>B,<<"onto">>=>M,<<"candidate">>=>C,<<"integration">>=>H,
      <<"preview">>=>H,<<"preview_main">>=>M,<<"resolution">>=>
          #{<<"verified">>=>true,<<"paths">>=>[?PATH],<<"candidate">>=>C,
            <<"tree">>=>git(Repo,["rev-parse",<<H/binary,"^{tree}">>]),
            <<"commit">>=>H,<<"main">>=>M}}.

runner_file(Names) ->
    <<"#!/usr/bin/env escript\n%%! +S 2:2\n-mode(compile).\nmain([]) ->\n"
      "    Src = filename:join([Here,\"..\",\"..\",\"src\"]),\n"
      "    [build(filename:join(Src,atom_to_list(M) ++ \".erl\")) || M <-\n"
      "        [erm_theme,erm_window_layout,erm_dm_ops,erm_menu_exec,erm_menu_model,erm_menu_x11,erm_menu_view,erm_menu,erm_menu_session,\n"
      "         ",Names/binary,"]],\n"
      "    Tests = [build(F) || F <- filelib:wildcard(filename:join(Here,\"*_tests.erl\"))],\n"
      "    case eunit:test(Tests,[verbose]) of ok -> ok; _ -> halt(1) end.\n">>.

runner_menu_test() ->
    Path = <<"apps/erm/test/menu_isolated/run.escript">>,
    Base = runner_file(<<"erm_appmenu,erm_passmenu,erm_clipmenu">>),
    L = runner_file(<<"erm_appmenu,erm_cli_apps,erm_launcher_catalog,erm_passmenu,erm_clipmenu">>),
    R = runner_file(<<"erm_appmenu,erm_appmenu_view,erm_passmenu,erm_clipmenu">>),
    Expected = runner_file(<<"erm_appmenu,erm_cli_apps,erm_launcher_catalog,erm_appmenu_view,erm_passmenu,erm_clipmenu">>),
    ?assertMatch({ok,Expected,#{<<"main_added">>:=[<<"erm_cli_apps">>,<<"erm_launcher_catalog">>],
                                <<"candidate_added">>:=[<<"erm_appmenu_view">>]}},
        erm_work_merge_memory:propose_runner(Path,Base,L,R)),
    Other = runner_file(<<"erm_menu_add, erm_appmenu,erm_passmenu,erm_clipmenu,erm_extra">>),
    ?assertMatch({ok,_,#{<<"candidate_added">>:=[<<"erm_menu_add">>,<<"erm_extra">>]}},
        erm_work_merge_memory:propose_runner(Path,Base,L,Other)).

runner_unsafe_test() ->
    Path = <<"apps/erm/test/menu_isolated/run.escript">>,
    B = runner_file(<<"erm_a,erm_b">>),
    L = runner_file(<<"erm_a,erm_left,erm_b">>),
    R = runner_file(<<"erm_a,erm_right,erm_b">>),
    [ ?assertEqual(hold,erm_work_merge_memory:propose_runner(Path,B,L,Unsafe))
      || Unsafe <- [B,L,<<"unknown">>,<<R/binary,"% unrelated edit\n">>,binary:copy(R,200),
                    runner_file(<<"erm_a,erm_right">>),runner_file(<<"erm_b,erm_right,erm_a">>),
                    runner_file(<<"erm_a,erm_right,erm_a,erm_b">>),
                    runner_file(<<"erm_a,erm_right,erm_right,erm_b">>),
                    runner_file(<<"erm_a,run(),erm_b">>),runner_file(<<"erm_a,?MACRO,erm_b">>) ] ],
    ?assertEqual(hold,erm_work_merge_memory:propose_runner(<<"apps/erm/build.escript">>,B,L,R)).
