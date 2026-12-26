%% Keep the standalone lab and its GTKGS registry out of the umbrella VM.
-module(erm_robotics_lab_tests).
-include_lib("eunit/include/eunit.hrl").

standalone_lab_test_() ->
    erm_isolated_runner:suite(?FILE, ?MODULE, "run.sh").
