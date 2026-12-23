-module(erm_work_patch_view_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_patch_view, [number/1]).

numbered_hunks_test() ->
    Header = <<"diff --git a/main b/main\nindex 123..456 100644\n--- a/main\n+++ b/main\n"
               "@@ -2 +2 @@ start() ->\n">>,
    More = <<"@@ -50,3 +51,4 @@\n">>,
    Patch = <<Header/binary,"-before\n+after\n",More/binary,
              " shared\n--- old text\n+++ new text\n+\n end.">>,
    ?assertEqual(<<Header/binary,"    2       -before\n          2 +after\n",More/binary,
                   "   50    51  shared\n   51       --- old text\n"
                   "         52 +++ new text\n         53 +\n   52    54  end.">>,
                 number(Patch)).

multiple_files_test() ->
    New = <<"diff --git a/new b/new\n--- /dev/null\n+++ b/new\n@@ -0,0 +1 @@\n">>,
    Binary = <<"diff --git a/img b/img\nBinary files a/img and b/img differ\n">>,
    Old = <<"diff --git a/old b/old\n--- a/old\n+++ /dev/null\n@@ -1 +0,0 @@\n">>,
    Patch = <<New/binary, "+first\n", Binary/binary, Old/binary, "-last\n">>,
    ?assertEqual(<<New/binary, "          1 +first\n", Binary/binary,
                   Old/binary, "    1       -last\n">>, number(Patch)).

exact_bytes_test() ->
    Header = <<"@@ -99999,2 +10,2 @@\r\n">>,
    Notice = <<"\\ No newline at end of file\r\n">>,
    New = <<"+",16#03BB/utf8,"\t\r\n">>,
    Patch = <<Header/binary, " \t\r\n-x\r\n", Notice/binary, New/binary, Notice/binary>>,
    ?assertEqual(<<Header/binary, " 99999     10  \t\r\n100000        -x\r\n", Notice/binary,
                   "           11 ", New/binary, Notice/binary>>, number(Patch)).

unsupported_diff_test() ->
    Valid = <<"@@ -1 +1 @@\n-old\n+new\n">>,
    lists:foreach(fun(Patch) -> ?assertEqual(Patch, number(Patch)) end,
        [<<>>, <<"Binary files differ\n">>, <<0, Valid/binary>>, <<255, Valid/binary>>,
         <<"@@ -1,2 +1,2 @@\n-old\n+new\n">>, <<Valid/binary, "+extra\n">>,
         <<Valid/binary, "@@ -0 +1 @@\n-o\n+n\n">>,
         <<Valid/binary, "@@ -1,100000000000000 +1 @@\n-a\n+b\n">>,
         <<Valid/binary, "@@@ -1 -2 +3 @@@\n">>, <<Valid/binary, "@@ -2 +2 @@\n!wrong\n">>]).

bounded_work_test() ->
    Header = <<"@@ -1 +1 @@\n-a\n+b\n">>,
    Many = <<Header/binary, (binary:copy(<<"\n">>,200000))/binary>>,
    Large = <<Header/binary, (binary:copy(<<"c">>,8 bsl 20))/binary>>,
    ?assert(number(Many) =:= Many),
    ?assert(number(Large) =:= Large).
