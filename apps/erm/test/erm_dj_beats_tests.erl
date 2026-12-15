-module(erm_dj_beats_tests).
-include_lib("eunit/include/eunit.hrl").

invalid_paths_test() ->
    [?assertMatch({error,_},erm_dj_beats:analyze(Path,0)) ||
        Path <- ["https://example.org/music.mp3","relative.mp3","/dev/null",[bad],
                 {"/tmp/any.mp3",-1},{"/tmp/any.mp3",<<"1">>}]],
    ?assertMatch({error,_},erm_dj_beats:analyze("/dev/null",-1)).

audio_windows_test_() ->
    case os:find_executable("ffmpeg") of
        false -> [];
        _ -> {timeout,20,fun verify_audio_windows/0}
    end.

verify_audio_windows() ->
    Root = filename:join(os:getenv("TMPDIR","/tmp"),"erm-beats-" ++ os:getpid() ++ "-" ++
                         integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(Root),
    try
        Path = filename:join(Root,"One [irregular rhythm].wav"),
        %% Untagged audio. Two uneven kick onsets and a high click follow a
        %% digital silence; the last kick is 24 dB quieter than the first.
        wav(Path,[silence(140),tone(80,70,24000),silence(320),tone(40,2800,16000),
                  silence(180),tone(60,85,1500),silence(125)]),
        {ok,#{start_ms:=0,end_ms:=945,step_ms:=20,frames:=Frames}}=erm_dj_beats:analyze(Path,0),
        ?assertEqual(48*3,byte_size(Frames)),
        ?assertEqual([140,540,760],onsets(Frames)),
        {Bass,High,_} = bin_at(Frames,160),
        ?assert(Bass > High + 45),
        {LowClick,HighClick,_} = bin_at(Frames,560),
        ?assert(HighClick > LowClick + 40),
        ?assertEqual({0,0,0},bin_at(Frames,440)),
        ?assertEqual({0,0,0},bin_at(Frames,920)),
        {ok,#{frames:=<<>>,start_ms:=1800,end_ms:=1800}}=erm_dj_beats:analyze(Path,1800),
        verify_seam(Root),
        verify_stereo(Root),
        verify_stream_choice(Path,Root)
    after file:del_dir_r(Root) end.

verify_seam(Root) ->
    Path=filename:join(Root,"seam.wav"),
    wav(Path,[silence(29600),tone(650,70,16000),silence(110),tone(80,70,16000),silence(100)]),
    Window=erm_dj_beats:window_ms(),
    {ok,#{end_ms:=Window,frames:=First}}=erm_dj_beats:analyze(Path,0),
    ?assertEqual([29600],onsets(First)),
    {ok,#{start_ms:=Window,end_ms:=30540,frames:=Next}}=erm_dj_beats:analyze(Path,Window),
    %% The sustained bass straddles 30 s. It must not cause another impact
    %% at the window boundary. A genuine new attack at 30.36 s is preserved.
    ?assertEqual([360],onsets(Next)),
    {ok,#{frames:=Seek}}=erm_dj_beats:analyze(Path,29900),
    ?assertEqual([460],onsets(Seek)).

verify_stereo(Root) ->
    Path=filename:join(Root,"wide.wav"),
    Mono=iolist_to_binary([silence(100),tone(60,80,16000),silence(100)]),
    Stereo= << <<S:16/little-signed,(-S):16/little-signed>> || <<S:16/little-signed>> <= Mono >>,
    wav(Path,2,Stereo),
    {ok,#{frames:=Frames}}=erm_dj_beats:analyze(Path,0),
    ?assertEqual([100],onsets(Frames)).

verify_stream_choice(Path,Root) ->
    Silent=filename:join(Root,"silence.wav"),
    Dual=filename:join(Root,"streams.mka"),
    wav(Silent,silence(945)),
    {ok,<<>>}=media_scan:audio_window(["-nostdin","-v","quiet","-i",Silent,"-i",Path,
            "-map","0:a:0","-map","1:a:0","-c:a","flac",Dual],64),
    {ok,#{frames:=Quiet}}=erm_dj_beats:analyze(Dual,0),
    ?assertEqual(binary:copy(<<0>>,byte_size(Quiet)),Quiet),
    {ok,#{frames:=Music}}=erm_dj_beats:analyze({Dual,1},0),
    ?assertEqual([140,540,760],onsets(Music)),
    ?assertMatch({error,_},erm_dj_beats:analyze({Dual,7},0)).

onsets(Bin) ->
    [I * 20 || I <- lists:seq(0,byte_size(Bin) div 3 - 1), binary:at(Bin,3*I+2) > 0].

bin_at(Bin,Ms) ->
    <<Bass,High,Onset>>=binary:part(Bin,(Ms div 20)*3,3),
    {Bass,High,Onset}.

silence(Ms) -> binary:copy(<<0,0>>,8*Ms).
tone(Ms,Hertz,Amp) ->
    << <<(round(Amp * math:sin(2 * math:pi() * Hertz * I / 8000))):16/little-signed>>
       || I <- lists:seq(0,8*Ms-1) >>.

wav(Path,Data) -> wav(Path,1,Data).
wav(Path,Channels,Data) ->
    Size=iolist_size(Data),
    Header= <<"RIFF",(36+Size):32/little,"WAVEfmt ",16:32/little,1:16/little,Channels:16/little,
              8000:32/little,(16000*Channels):32/little,(2*Channels):16/little,16:16/little,"data",Size:32/little>>,
    ok=file:write_file(Path,[Header,Data]).
