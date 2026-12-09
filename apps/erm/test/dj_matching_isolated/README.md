Run `apps/erm/test/dj_matching_isolated/run.sh` with Erlang and the umbrella
dependencies on `ERL_LIBS`. Set `ECDJ_ECAI_ROOT` only when the ECAI application
is outside the usual `apps/ecai` location. `ERL` may point to an Erlang executable.

The suite compiles the real matcher, catalogue, playlist, cache boundary and
ECAI recommender with warnings as errors. It checks artist/genre/BPM constraints,
missing BPM, repetition, old playlist persistence, tagged title/tempo extraction,
ranking and cache rows excluded from unrestricted local playback. A private
`ffprobe` executable supplies deterministic tags in the metadata tests. No real
audio player, network retrieval, model or microphone is started.
