%%% Bounded, session-local quarantine. Never remove signed events from the feed
%%% store because a host, decoder or the local network is temporarily unhealthy.
-module(erm_lens_playability).
-export([new/0, key/1, reject/4, filter/3, prune/2, summary/2, classify/1]).

-define(MAX_FAILURES, 512).

new() -> #{}.

key(Media) ->
    %% Diagnostics retain a fixed-size digest, not signed URLs or credentials.
    crypto:hash(sha256, term_to_binary({maps:get(url, Media, undefined),
        maps:get(sha256, Media, <<>>), maps:get(mime, Media, undefined)})).

reject(Media, Reason, Now, Failures) ->
    Current = prune(Failures, Now),
    Category = classify(Reason),
    case Category of
        local_unavailable -> Current;
        busy -> Current;
        _ ->
            Updated = Current#{key(Media) => #{reason => Category,
                at => Now, until => Now + ttl(Category)}},
            %% Deterministic eviction keeps memory bounded during long sessions.
            Ordered = lists:sort([{maps:get(at, V), K} || {K, V} <- maps:to_list(Updated)]),
            Drop = lists:sublist(Ordered, max(0, map_size(Updated) - ?MAX_FAILURES)),
            maps:without([K || {_, K} <- Drop], Updated)
    end.

filter(Rows, Failures, Now) ->
    Live = prune(Failures, Now),
    lists:filtermap(fun(Post) ->
        case maps:get(videos, Post, []) of
            [] -> {true, Post};
            Videos ->
                case [M || M <- Videos, not maps:is_key(key(M), Live)] of
                    [] -> false;
                    Remaining -> {true, Post#{videos := Remaining}}
                end
        end
    end, Rows).

prune(Failures, Now) ->
    maps:filter(fun(_, V) -> maps:get(until, V) > Now end, Failures).

summary(Failures, Now) ->
    Live = prune(Failures, Now),
    Counts = maps:fold(fun(_, #{reason := Reason}, Acc) ->
        Acc#{Reason => maps:get(Reason, Acc, 0) + 1}
    end, #{}, Live),
    #{quarantined => map_size(Live), reasons => Counts}.

ttl(unsupported) -> 3600000;
ttl(corrupt) -> 3600000;
ttl(policy) -> 3600000;
ttl(native_error) -> 3600000;
ttl(not_found) -> 600000;
ttl(_) -> 60000.

classify({error, Reason}) -> classify(Reason);
classify({decoder_exit_status, _}) -> unknown;
classify(#{reason := media_backend_unavailable}) -> local_unavailable;
classify(#{message := _}) -> native_error;
classify(Reason) when is_atom(Reason) -> classify(atom_to_binary(Reason, utf8));
classify(Reason) when is_binary(Reason) ->
    Categories = [
        {local_unavailable, [python3_not_found, ffmpeg_unavailable, ffprobe_unavailable,
            media_script_not_found, media_backend_unavailable, local_storage_unavailable,
            unsafe_cache_directory, cache_not_owned_by_user]},
        {busy, [media_queue_full]},
        {unsupported, [unsupported_video_type, unsupported_video_codec]},
        {corrupt, [invalid_video, video_decode_failed, video_remux_failed,
            image_hash_mismatch, invalid_image_hash, unsafe_cache_entry,
            unsafe_decoder_path, invalid_media_request]},
        {policy, [video_too_large, image_too_large, video_duration_limit,
            invalid_video_limit, image_host_not_allowed, non_public_image_address,
            https_only_no_credentials, invalid_url, invalid_host]},
        {timeout, [decoder_timeout, video_prepare_timeout, video_decode_timeout,
            image_deadline]},
        {network, [dns_empty, truncated_video_body, truncated_image_body,
            image_decode_or_io_failed]},
        {native_error, [native_video_error, media_decode_failed, native_no_video, video_no_frames]}
    ],
    case [Category || {Category, Codes} <- Categories,
            lists:any(fun(Code) -> atom_to_binary(Code, utf8) =:= Reason end, Codes)] of
        [Category] -> Category;
        [] -> http_category(Reason)
    end;
classify(_) -> unknown.

http_category(<<"video_http_status_", Code:3/binary>>) -> http_status(Code);
http_category(<<"image_http_status_", Code:3/binary>>) -> http_status(Code);
http_category(_) -> unknown.
http_status(<<"404">>) -> not_found;
http_status(<<"410">>) -> not_found;
http_status(<<A, B, C>>) when A >= $1, A =< $5, B >= $0, B =< $9, C >= $0, C =< $9 -> network;
http_status(_) -> unknown.
