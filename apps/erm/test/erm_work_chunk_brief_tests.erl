-module(erm_work_chunk_brief_tests).
-include_lib("eunit/include/eunit.hrl").

-define(ERL, <<"apps/erm/src/erm_workbench.erl">>).

literal_note_test() ->
    B = #{main => <<"wb_copy_extra\nwb_copy\n">>,candidate => <<"wb_copy wb_copy_extra\n">>,
          note => <<"Check wb_copy and wb_absent, wb_copy, .* <input>">>},
    ?assertEqual(<<"wb_copy in this chunk on main line 2 and candidate line 1. "
                   "wb_absent is absent from both sides of this chunk. ">>,
                 erm_work_chunk_brief:references(B)),
    ?assertEqual(<<>>,erm_work_chunk_brief:references(B#{note := <<".*">>})),
    ?assertEqual(<<>>,erm_work_chunk_brief:references(B#{main := binary:copy(<<"X">>,65537)})).

%% Use real diff3 parsing so a summary for one chunk cannot depend on a
%% neighbouring change in the file, even when both suggestions are ready.
workbench_chunk_test() ->
    B = <<"handle_info({gtkgs, wb_stop_worker, click, _, _}, #{job := idle, confirm := none} = S) ->\n">>,
    M = <<"handle_info({gtkgs, wb_retry_eligible, click, _, _}, #{job := idle, confirm := none} = S) ->\n"
          "    {noreply, retry_eligible(S)};\n",B/binary>>,
    C = <<"click(wb_stop_worker, #{job := idle, confirm := none} = S) ->\n">>,
    F = <<"    item := undefined, reviewed := undefined, confirm := none}));\n">>,
    L = <<"    item := undefined, reviewed := undefined, previewed := undefined, confirm := none}));\n">>,
    R = <<"    selected := undefined, item := undefined, reviewed := undefined, confirm := none}));\n">>,
    Draft = iolist_to_binary([chunk(M,B,C),"\n",chunk(L,F,R)]),
    File = #{<<"path">> => ?ERL, <<"proposed">> => Draft, <<"main">> => <<M/binary,L/binary>>,
             <<"base">> => <<B/binary,F/binary>>, <<"candidate">> => <<C/binary,R/binary>>},
    {ok,[Stop,Reset]} = erm_work_chunks:inspect(File,Draft),
    ?assertMatch(#{auto := {clicks,_}}, Stop),
    ?assertMatch(#{auto := {fields,_}}, Reset),
    ?assertEqual(<<"Main handles Retry eligible. The candidate moves Stop worker to click/2.">>,
                 erm_work_chunk_brief:describe(?ERL,Stop)),
    ?assertEqual(<<"Main clears the preview status. The candidate clears the selection.">>,
                 erm_work_chunk_brief:describe(?ERL,Reset)),
    contains(erm_work_chunk_brief:review(?ERL,Stop), <<"confirmation state">>),
    contains(erm_work_chunk_brief:review(?ERL,Reset), <<"both resets">>).

chunk(M,B,C) ->
    ["<<<<<<< main\n",M,"||||||| base\n",B,"=======\n",C,">>>>>>> candidate\n"].

function_and_test_test() ->
    Block = #{main => <<"render() -> changed.\n">>,base => <<"render() -> ok.\n">>,
              candidate => <<"draw() -> ok.\n">>},
    contains(erm_work_chunk_brief:describe(?ERL,Block),<<"edits code for render">>),
    contains(erm_work_chunk_brief:describe(?ERL,Block),<<"with code for draw">>),
    Test = Block#{main := <<"    true = register(wb_slow_verifier, self()),\n">>,
                  candidate := <<"    OldMerge = W(wb_merge),\n">>},
    contains(erm_work_chunk_brief:describe(?ERL,Test),<<"Merge button">>),
    contains(erm_work_chunk_brief:review(?ERL,Test),<<"stale button">>).

text_and_deletion_test() ->
    Path = <<"apps/erm/doc/review.md">>,
    T = <<"a\nb\n">>,
    Block = #{base => T, main => <<>>, candidate => <<"new text\n">>},
    ?assertEqual(<<"Main removes 2 lines. The candidate replaces 2 lines with one line.">>,
                 erm_work_chunk_brief:describe(Path,Block)),
    contains(erm_work_chunk_brief:review(Path,Block),<<"deletes">>),
    contains(erm_work_chunk_brief:describe(Path,Block#{main := T}),<<"keeps the base">>),
    contains(erm_work_chunk_brief:describe(Path,Block#{candidate := <<>>}),<<"same change">>),
    contains(erm_work_chunk_brief:describe(Path,Block#{base := <<>>}),<<"adds one line">>).

bounded_untrusted_text_test() ->
    Secret = <<"never-print-this">>,
    Untrusted = <<"    set(wb_title, {label, \"",Secret/binary,"\"}),\n",255,27,0>>,
    Long = binary:copy(<<Secret/binary,"\n">>,8000),
    lists:foreach(fun(Path) ->
        lists:foreach(fun(Bytes) ->
            B = #{base => <<>>, main => Bytes, candidate => <<"\n">>},
            lists:foreach(fun(Text) ->
                ?assert(is_binary(Text)),
                ?assert(byte_size(Text) < 200),
                ?assertEqual(Text,unicode:characters_to_binary(Text)),
                ?assertEqual(nomatch,binary:match(Text,[Secret,<<0>>,<<27>>,<<"\n">>]))
            end,[erm_work_chunk_brief:describe(Path,B),erm_work_chunk_brief:review(Path,B)])
        end,[Untrusted,Long])
    end,[?ERL,<<"notes.txt">>]).

contains(Text,Needle) -> ?assertNotEqual(nomatch,binary:match(Text,Needle)).
