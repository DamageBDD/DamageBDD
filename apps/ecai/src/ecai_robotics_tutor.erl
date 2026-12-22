-module(ecai_robotics_tutor).
-export([explain/1,approved_explanation/3]).
%% Offline is the default. The trusted parent-side integration owns its
%% transport, authorization and endpoint. No child notes or tool calls.
explain(Id)->case ecai_robotics_lessons:lesson(Id) of
    {ok,{_,_,Q,_}}->{ok,#{source=>offline_lesson,text=>unicode:characters_to_binary(Q)}};
    E->E
end.
approved_explanation(Id,#{approved:=true},Adapter) when is_function(Adapter,1)->
    case ecai_robotics_lessons:prompt(Id) of
        {ok,Prompt}->
            try Adapter(Prompt) of
                {ok,B} when is_binary(B),byte_size(B)=<8192 ->
                    {ok,#{source=>parent_approved_external,text=>B,executable=>false}};
                _->{error,invalid_explanation}
            catch _:_->{error,adapter_failed} end;
        E->E
    end;
approved_explanation(_,_,_)->{error,not_approved}.
