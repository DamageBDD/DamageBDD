-module(ecai_robotics_notebook).
-export([save/3,list/0]).
dir()->filename:join([os:getenv("HOME"),".local","share","ecai","robotics-notebook"]).
save(Id,Prediction,Observation) when is_binary(Prediction),byte_size(Prediction)=<4096,
                                     is_binary(Observation),byte_size(Observation)=<4096 ->
    case ecai_robotics_lessons:lesson(Id) of
        {ok,_}->
            D=dir(),ok=filelib:ensure_dir(filename:join(D,"entry")),ok=file:change_mode(D,8#700),
            Name=integer_to_list(erlang:system_time(microsecond))++"-"++integer_to_list(erlang:unique_integer([positive]))++".txt",
            Path=filename:join(D,Name),
            Data=unicode:characters_to_binary(io_lib:format("Lesson: ~p~nEvidence: learner observation (not independently verified)~nPrediction: ~ts~nObservation: ~ts~n",[Id,Prediction,Observation])),
            case file:open(Path,[write,binary,exclusive]) of
                {ok,F}->try ok=file:change_mode(Path,8#600),ok=file:write(F,Data),{ok,Name} after file:close(F) end;
                E->E
            end;
        E->E
    end;
save(_,_,_)->{error,invalid_note}.
list()->file:list_dir(dir()).
