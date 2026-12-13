-module(erm_dj_artwork_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

invalid_inputs_test() ->
    ?assertEqual(none, erm_dj_artwork:resolve(<<"https://ektoplazm.com/files/cover.mp3">>)),
    ?assertEqual(none, erm_dj_artwork:resolve("/dev/null")),
    ?assertEqual(none, erm_dj_artwork:display_file(<<"invalid">>, 0)).

%% Standalone installations can omit either tool. With FFmpeg present, exercise
%% actual embedded pictures, ordinary video and album sidecars.
local_media_test_() ->
    case {os:find_executable("ffprobe"), os:find_executable("ffmpeg")} of
        {false, _} -> [];
        {_, false} -> [];
        _ -> {timeout, 25, fun local_media/0}
    end.

local_media() ->
    Root = filename:join(os:getenv("TMPDIR","/tmp"),
             "erm-dj-art-" ++ os:getpid() ++ "-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(Root),
    try
        Dir = filename:join(Root, "Session"),
        ok = file:make_dir(Dir),
        Embedded = filename:join(Dir, "01 Track.mp3"),
        Stereo = ["-f","lavfi","-i","anullsrc=r=44100:cl=stereo"],
        Image = ["-f","lavfi","-i","color=c=red:s=640x480"],
        Back = ["-f","lavfi","-i","color=c=blue:s=48x48"],
        make_media(Stereo ++ Back ++ Image ++ ["-map","0:a","-map","1:v","-map","2:v","-t","0.15",
            "-id3v2_version","3","-c:a","mp3","-c:v","mjpeg","-threads","1",
            "-frames:v:0","1","-frames:v:1","1","-metadata:s:v:0","comment=Cover (back)",
            "-metadata:s:v:1","comment=Cover (front)",Embedded]),
        {ok, Jpeg} = erm_dj_artwork:resolve(Embedded),
        ?assert(byte_size(Jpeg) =< 262144),
        Cover = filename:join(Dir, "cover.jpg"),
        ok = file:write_file(Cover, Jpeg),
        %% The second (front) cover is 640x480, while the first is square.
        {ok, <<"256x192\n">>} = media_scan:probe(["-v","quiet","-select_streams","v:0",
            "-show_entries","stream=width,height","-of","csv=s=x:p=0","-i",Cover], 256),

        AlbumTrack = filename:join(Dir, "02 Track.mp3"),
        make_media(Stereo ++ ["-t","0.1","-metadata","album=Session",AlbumTrack]),
        ?assertMatch({ok, <<255,216,255,_/binary>>}, erm_dj_artwork:resolve(AlbumTrack)),
        OtherTrack = filename:join(Dir, "Mixed [03].mp3"),
        make_media(Stereo ++ ["-t","0.1","-metadata","album=Other release",OtherTrack]),
        ?assertEqual(none, erm_dj_artwork:resolve(OtherTrack)),
        ok = file:write_file(filename:rootname(OtherTrack) ++ ".jpg", Jpeg),
        ?assertMatch({ok, _}, erm_dj_artwork:resolve(OtherTrack)),

        Video = filename:join(Dir, "normal.mp4"),
        make_media(Image ++ ["-frames:v","1","-c:v","mpeg4",Video]),
        ?assertEqual(none, erm_dj_artwork:resolve(Video)),
        verify_display_slots(Root, Jpeg)
    after
        file:del_dir_r(Root)
    end.

make_media(Args) ->
    {ok, <<>>} = media_scan:thumbnail(["-v","quiet","-nostdin","-filter_threads","1"] ++
                                      Args, 1024).

verify_display_slots(Root, Jpeg) ->
    Previous = os:getenv("ERM_USER_RUNTIME_DIR"),
    os:putenv("ERM_USER_RUNTIME_DIR", Root),
    try
        {ok, First} = erm_dj_artwork:display_file(Jpeg, 0),
        {ok, Second} = erm_dj_artwork:display_file(Jpeg, 1),
        {ok, First} = erm_dj_artwork:display_file(Jpeg, 0),
        ?assertNotEqual(First, Second),
        ?assertEqual({ok, Jpeg}, file:read_file(First)),
        {ok, #file_info{mode = Mode}} = file:read_file_info(First),
        ?assertEqual(8#600, Mode band 8#777),
        {ok, Files} = file:list_dir(filename:dirname(First)),
        ?assertEqual(["cover-0.jpg","cover-1.jpg"], lists:sort(Files))
    after
        case Previous of
            false -> os:unsetenv("ERM_USER_RUNTIME_DIR");
            _ -> os:putenv("ERM_USER_RUNTIME_DIR",Previous)
        end
    end.
