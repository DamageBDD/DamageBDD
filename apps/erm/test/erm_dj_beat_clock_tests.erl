-module(erm_dj_beat_clock_tests).
-include_lib("eunit/include/eunit.hrl").

%% Hold each decode until the test supplies its result. Deliberately irregular
%% onsets and energy in every bin ensure a clock driven by BPM/RMS cannot pass.
with_clock(Fun) ->
    Owner = self(),
    Analyze = fun(Media, Start) ->
        Owner ! {decode,self(),Media,Start},
        receive {decoded,Result} -> Result end
    end,
    {ok,Clock} = erm_dj_beat_clock:start_link(Owner,Analyze),
    try Fun(Clock)
    after
        Ref=monitor(process,Clock), erm_dj_beat_clock:stop(Clock),
        receive {'DOWN',Ref,process,Clock,_}->ok after 500->error(clock_stop_timeout) end
    end.

anchor(Clock,Media,Pos,Speed) ->
    erm_dj_beat_clock:sync(Clock,Media,Pos,Speed,erlang:monotonic_time(millisecond)).

decoder(Media,Start) ->
    receive {decode,Pid,Media,Start}->Pid after 500->error({missing_decode,Media,Start}) end.

decoded(Pid, Start, Length, Peaks) ->
    Packed = << <<90,70,(proplists:get_value(Offset,Peaks,0))>>
                  || Offset <- lists:seq(0,Length-1,20) >>,
    Pid ! {decoded,{ok,#{frames=>Packed,step_ms=>20,start_ms=>Start,end_ms=>Start+Length}}}.

beat(Clock,Media,At,Timeout) ->
    receive
        {dj_beat,Clock,Media,At,Strength}->Strength;
        {dj_beat,Clock,Other,Time,_}->error({unexpected_beat,Other,Time})
    after Timeout->error({missing_beat,Media,At})
    end.
quiet(Clock,Time) ->
    receive {dj_beat,Clock,_,At,_}->error({unexpected_beat,At}) after Time->ok end.

irregular_onsets_and_speed_test() ->
    with_clock(fun(C) ->
        M= <<"file.mp3">>, anchor(C,M,1000,1),
        decoded(decoder(M,0),0,1800,[{100,130},{1120,255},{1440,128}]),
        ?assertEqual(1.0,beat(C,M,1120,400)),
        %% Small clock corrections must not replay the onset we just saw.
        anchor(C,M,1110,2), quiet(C,65),
        ?assertEqual(128/255,beat(C,M,1440,210)),
        quiet(C,40)
    end).

seek_and_stream_change_test() ->
    with_clock(fun(C) ->
        A={<<"set.mkv">>,1}, B={<<"set.mkv">>,3},
        anchor(C,A,0,1), Old=decoder(A,0), Mon=monitor(process,Old),
        anchor(C,A,37000,1),
        receive {'DOWN',Mon,process,Old,killed}->ok after 500->error(obsolete_decoder) end,
        New=decoder(A,30000), decoded(New,30000,7600,[{200,255},{7160,200}]),
        anchor(C,A,37120,1), beat(C,A,37160,230),
        anchor(C,B,37170,1), NewStream=decoder(B,30000),
        decoded(NewStream,30000,8000,[{7200,186}]), beat(C,B,37200,180),
        %% A backward seek into the same decoded window re-arms its onsets.
        anchor(C,B,36900,2), beat(C,B,37200,300)
    end).

prefetch_crosses_window_without_gap_test() ->
    with_clock(fun(C) ->
        M= <<"local.flac">>, anchor(C,M,29740,1),
        decoded(decoder(M,0),0,30000,[{29880,180}]),
        Next=decoder(M,30000), decoded(Next,30000,1000,[{60,252}]),
        beat(C,M,29880,380), beat(C,M,30060,400)
    end).

stall_and_decoder_failure_test() ->
    with_clock(fun(C) ->
        M= <<"stall.flac">>, anchor(C,M,0,1),
        decoded(decoder(M,0),0,1200,[{400,190},{700,210}]),
        timer:sleep(170), anchor(C,M,0,1), quiet(C,430),
        anchor(C,M,660,1), beat(C,M,700,200),
        anchor(C,M,60000,1),
        Mid=decoder(M,60000), Mid ! {decoded,{error,missing_ffmpeg}},
        anchor(C,M,60025,1),
        receive {decode,_,M,60000}->error(retried_failed_window) after 50->ok end
    end).

stale_anchor_and_late_decode_test() ->
    with_clock(fun(C) ->
        M= <<"long.flac">>, Now=erlang:monotonic_time(millisecond),
        %% The report is already old on arrival. Neither the old attacks nor
        %% the attack beyond the prediction horizon should flash.
        erm_dj_beat_clock:sync(C,M,0,1,Now-1550),
        decoded(decoder(M,0),0,2800,[{680,192},{780,230},{1900,255},{2480,210}]),
        quiet(C,420),
        anchor(C,M,2380,1),
        erm_dj_beat_clock:sync(C,M,61000,1,Now-500),
        beat(C,M,2480,250),
        receive {decode,_,M,60000}->error(stale_seek) after 0->ok end
    end).

normal_owner_exit_cancels_decode_test() ->
    Test=self(),
    Owner=spawn(fun() ->
        {ok,C}=erm_dj_beat_clock:start_link(self(),fun(_,_) ->
            Test ! {pending,self()},receive finish->ok end
        end),
        Test ! {clock,C},anchor(C,<<"a.mp3">>,0,1),
        receive close->ok end
    end),
    C=receive {clock,Clock}->Clock after 500->error(no_clock) end,
    Worker=receive {pending,Pid}->Pid after 500->error(no_decoder) end,
    CM=monitor(process,C), WM=monitor(process,Worker), Owner!close,
    receive {'DOWN',CM,process,C,normal}->ok after 500->error(owner_cleanup) end,
    receive {'DOWN',WM,process,Worker,killed}->ok after 500->error(decoder_cleanup) end.
