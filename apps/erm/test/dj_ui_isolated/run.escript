#!/usr/bin/env escript
%%! +S 2:2
main(_) ->
    TestDir=filename:dirname(filename:absname(escript:script_name())),
    Root=filename:absname(filename:join(TestDir,"../../../..")),
    TmpBase=case os:getenv("TMPDIR") of false->"/tmp";D->D end,
    Tmp=filename:join(TmpBase,"erm-dj-ui-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(Tmp),
    try
        lists:foreach(fun(F)->
            Target=filename:join(Tmp,filename:basename(F,".fixture")),
            {ok,_}=file:copy(F,Target),compile(Target,Tmp,Root)
        end,filelib:wildcard(filename:join(TestDir,"*.fixture"))),
        compile(filename:join(Root,"apps/erm/src/erm_mpv.erl"),Tmp,Root),
        compile(filename:join(TestDir,"erm_dj_ui_tests.erl"),Tmp,Root),
        true=code:add_patha(Tmp),ok=file:set_cwd(Root),
        case eunit:test(erm_dj_ui_tests,[verbose]) of ok->ok;_->error(tests_failed) end
    after file:del_dir_r(Tmp) end.
compile(File,Tmp,Root)->
    case compile:file(File,[{d,erm_isolated},report,warnings_as_errors,{outdir,Tmp},
            {i,filename:join(Root,"apps/erm/include")}]) of
        {ok,_}->ok;Error->error({compile_failed,File,Error})
    end.
