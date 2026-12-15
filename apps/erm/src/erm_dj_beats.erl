%% Sample the same local recording the Listening player loaded. The beat clock
%% indexes this small envelope by MPV media time; decoding does not use the
%% audio output or the microphone. Run analyze/2 in a cancellable worker.
-module(erm_dj_beats).
-export([analyze/2, window_ms/0]).

-define(WINDOW_MS, 30000).
-define(STEP_MS, 20).
-define(SAMPLES_PER_MS, 8).
-define(STEREO_BYTES, 4).
-define(FRAME_BYTES, (?STEP_MS * ?SAMPLES_PER_MS * ?STEREO_BYTES)).
-define(PREROLL_MS, 400).

-record(meter, {filters = {0.0,0.0,0.0,0.0}, previous_bass = 0, previous_high = 0,
                mean_rise = 0.0, refractory = 0}).

window_ms() -> ?WINDOW_MS.

-spec analyze(file:filename_all() | {file:filename_all(), non_neg_integer()}, non_neg_integer()) ->
    {ok, #{start_ms := non_neg_integer(), end_ms := non_neg_integer(),
           step_ms := pos_integer(), frames := binary()}} | {error, term()}.
analyze({Path, StreamIndex}, Start) when is_integer(StreamIndex), StreamIndex >= 0 ->
    analyze_local(Path, "0:" ++ integer_to_list(StreamIndex), Start);
analyze(Path, Start) -> analyze_local(Path, "0:a:0", Start).

analyze_local(Path0, Stream, Start) when (is_binary(Path0) orelse is_list(Path0)), is_integer(Start), Start >= 0 ->
    try unicode:characters_to_list(Path0) of
        Path when is_list(Path) ->
            case filename:pathtype(Path) =:= absolute andalso filelib:is_regular(Path) of
                true -> decode(Path, Stream, Start);
                false -> {error, local_audio_required}
            end;
        _ -> {error, local_audio_required}
    catch error:badarg -> {error, local_audio_required} end;
analyze_local(_, _, _) -> {error, invalid_window}.

decode(Path, Stream, Start) ->
    %% Warm the filters and adaptive onset threshold across seeks and seams.
    %% A whole number of bins keeps the first returned sample aligned to Start.
    Warm = min(?PREROLL_MS, (Start div ?STEP_MS) * ?STEP_MS),
    Duration = ?WINDOW_MS + Warm,
    MaxBytes = Duration * ?SAMPLES_PER_MS * ?STEREO_BYTES,
    Args = ["-nostdin","-v","quiet","-threads","1","-filter_threads","1",
            "-max_alloc","33554432","-protocol_whitelist","file",
            "-format_whitelist","mp3,flac,mov,ogg,asf,matroska,wav,aiff,ape,wv,tta,aac,mpc,mpc8",
            "-analyzeduration","2000000","-probesize","8388608","-ss",milliseconds(Start - Warm),
            "-i",Path,"-map",Stream,"-vn","-sn","-dn","-t",milliseconds(Duration),
            "-ac","2","-ar","8000","-c:a","pcm_s16le","-f","s16le","pipe:1"],
    case media_scan:audio_window(Args, MaxBytes) of
        {ok, PCM} when byte_size(PCM) rem ?STEREO_BYTES =:= 0 -> pack_window(PCM, Start, Warm);
        {ok, _} -> {error, invalid_pcm};
        Error -> Error
    end.

milliseconds(Value) -> integer_to_list(Value) ++ "ms".

pack_window(PCM, Start, Warm) ->
    Samples = byte_size(PCM) div ?STEREO_BYTES,
    Envelopes = iolist_to_binary(lists:reverse(frames(PCM, #meter{}, []))),
    Offset = min(byte_size(Envelopes), Warm div ?STEP_MS * 3),
    Packed = binary:part(Envelopes, Offset, byte_size(Envelopes) - Offset),
    Duration = max(0,(Samples + ?SAMPLES_PER_MS - 1) div ?SAMPLES_PER_MS - Warm),
    {ok, #{start_ms => Start, end_ms => Start + Duration, step_ms => ?STEP_MS, frames => Packed}}.

frames(<<>>, _, Acc) -> Acc;
frames(PCM, Meter, Acc) ->
    Size = min(byte_size(PCM), ?FRAME_BYTES),
    <<Block:Size/binary, Rest/binary>> = PCM,
    {Filters, BassPower, HighPower} = band_power(Block, Meter#meter.filters, 0.0, 0.0),
    ChannelSamples = Size div 2,
    Bass = level(BassPower, ChannelSamples),
    High = level(HighPower, ChannelSamples),
    %% Positive changes in log band energy detect both kicks and bright
    %% attacks. Compare with recent variation and suppress duplicate hits
    %% across adjacent bins of the same attack.
    Rise = max(0,max(Bass - Meter#meter.previous_bass, High - Meter#meter.previous_high)),
    Excess = Rise - max(7.0, 2.5 * Meter#meter.mean_rise),
    {Onset, Cooldown} = case Meter#meter.refractory =:= 0 andalso Excess > 0 of
        true -> {min(255, round(28 + 4 * Excess)), 3};
        false -> {0, max(0, Meter#meter.refractory - 1)}
    end,
    Next = #meter{filters=Filters, previous_bass=Bass, previous_high=High,
                  mean_rise=Meter#meter.mean_rise + 0.1 * (Rise - Meter#meter.mean_rise),
                  refractory=Cooldown},
    frames(Rest, Next, [<<Bass,High,Onset>>|Acc]).

%% First-order low-pass at 150 Hz and complementary high-pass at 1.4 kHz
%% for 8 kHz PCM. Sum power across channels after filtering so out-of-phase
%% stereo (or a sound panned hard to one side) still drives the scene.
band_power(<<Left:16/little-signed,Right:16/little-signed,Rest/binary>>,
           {LowL,MidL,LowR,MidR}, BassPower, HighPower) ->
    BassL = LowL + 0.1111 * (Left - LowL),
    BassR = LowR + 0.1111 * (Right - LowR),
    MidL1 = MidL + 0.6670 * (Left - MidL),
    MidR1 = MidR + 0.6670 * (Right - MidR),
    HighL = Left - MidL1,
    HighR = Right - MidR1,
    band_power(Rest, {BassL,MidL1,BassR,MidR1}, BassPower + BassL*BassL + BassR*BassR,
               HighPower + HighL*HighL + HighR*HighR);
band_power(<<>>, Filters, BassPower, HighPower) -> {Filters, BassPower, HighPower}.

level(Power, Samples) ->
    RMS = math:sqrt(Power / Samples) / 32768,
    case RMS < 0.0015 of
        true -> 0;
        false -> min(255, round(255 * math:log(1 + 48 * RMS) / math:log(49)))
    end.
