%%% Pure presentation rules shared by the native UI and layout tests.
-module(erm_lens_theme).
-export([stylesheet/0, empty/3, media_height/2, tab_classes/2, icon/1]).

stylesheet() ->
    <<".lens-feed { background: #0d0e14; color: #f3f3fa; font-family: sans-serif; font-size: 14px; } "
      ".lens-feed label { color: #f3f3fa; } "
      ".lens-feed button label { color: inherit; } "
      ".lens-feed .lens-header { padding: 4px 0; } "
      ".lens-feed .lens-header .lens-header { padding: 0; } "
      ".lens-feed .lens-brand { font-size: 21px; font-weight: 800; letter-spacing: -0.6px; } "
      ".lens-feed .lens-mark { color: #c1a1ff; font-size: 23px; font-weight: 900; } "
      ".lens-feed .lens-muted { color: #a7a7bd; font-size: 12px; } "
      ".lens-feed .lens-caption { color: #e0e0ed; font-size: 14px; } "
      ".lens-feed .lens-author { color: #f3f3fa; font-weight: 700; font-size: 13px; } "
      ".lens-feed .lens-counts { color: #aaaabe; font-size: 12px; } "
      ".lens-feed button { background-image: none; background-color: #242530; color: #ededf7; "
      "border: 1px solid #383946; border-radius: 12px; box-shadow: none; text-shadow: none; padding: 6px 10px; } "
      ".lens-feed button:hover { background-color: #343543; border-color: #626076; } "
      ".lens-feed button:active { background-color: #454257; } "
      ".lens-feed button:focus-visible { outline: 2px solid #c6a7ff; outline-offset: 2px; } "
      ".lens-feed button:disabled { color: #747485; background-color: #171820; border-color: #242530; } "
      ".lens-feed .lens-icon { border-color: transparent; background-color: transparent; padding: 6px; } "
      ".lens-feed .lens-icon:hover { background-color: #292936; } "
      ".lens-feed .lens-tabs { background-color: #181922; border-radius: 14px; padding: 4px; } "
      ".lens-feed .lens-tabs .lens-tabs { padding: 0; background-color: transparent; } "
      ".lens-feed .lens-tab { background-color: transparent; border-color: transparent; color: #a9a9bd; "
      "font-size: 12px; font-weight: 600; padding: 5px 8px; border-radius: 10px; } "
      ".lens-feed .lens-tab-active { background-color: #b499ff; color: #171126; font-weight: 800; } "
      ".lens-feed .lens-tab-active:hover { background-color: #c7b0ff; color: #171126; } "
      ".lens-feed .lens-primary { background-color: #b499ff; border-color: #b499ff; color: #171126; font-weight: 700; } "
      ".lens-feed .lens-primary:hover { background-color: #c7b0ff; border-color: #c7b0ff; } "
      ".lens-feed .lens-card { background-color: #191a24; border: 1px solid #2a2b39; border-radius: 20px; padding: 12px; } "
      ".lens-feed .lens-media { background-color: #050609; border-radius: 12px; } "
      ".lens-feed .lens-empty { background-color: #171821; border: 1px solid #2a2b39; border-radius: 24px; padding: 24px 16px; } "
      ".lens-feed .lens-empty-mark { color: #b499ff; font-size: 38px; font-weight: 800; } "
      ".lens-feed .lens-empty-title { font-size: 21px; font-weight: 800; } "
      ".lens-feed .lens-empty-copy { color: #b5b5ca; font-size: 14px; } "
      ".lens-feed .lens-footer { border-top: 1px solid #262733; padding-top: 8px; } "
      ".lens-feed .lens-footer .lens-footer { border: none; padding: 0; } "
      ".lens-feed entry { background-color: #191a24; color: #f3f3fa; border: 1px solid #444455; "
      "border-radius: 10px; box-shadow: none; padding: 8px; } "
      ".lens-feed entry:focus { border-color: #b499ff; } "
      ".lens-feed scrolledwindow, .lens-feed viewport { background-color: transparent; } "
      ".lens-feed scrollbar slider { background-color: #4e4b62; border-radius: 8px; min-width: 4px; }">>.

tab_classes(Mode, Mode) -> <<"lens-tab lens-tab-active">>;
tab_classes(_, _) -> <<"lens-tab">>.

media_height(ViewHeight, Width) when is_number(ViewHeight), is_number(Width) ->
    round(max(260, min(560, min(ViewHeight - 175, Width * 16 / 9))));
media_height(_, _) -> 380.

empty(Mode, Info, Sync) ->
    Health = maps:get(health, Info, #{}),
    States = [maps:get(state, V, connecting) || V <- maps:values(Sync), is_map(V)],
    case maps:get(state, Health, ready) of
        verifier_unavailable ->
            {"Verification unavailable", "This installation cannot verify posts yet. Update ERM, then refresh. Feed details explains what needs attention."};
        verifier_failed ->
            {"Posts could not be verified", "The relay sample arrived, but verification failed. Open Feed details to see what needs attention."};
        events_rejected ->
            {"No posts passed verification", "This relay sample contained posts Lens could not accept. Try another sample, or open Feed details."};
        _ -> empty_feed(Mode, States)
    end.

empty_feed(Mode, States) when States =/= [] ->
    case lists:all(fun(X) -> X =:= error end, States) of
        true -> {"Could not reach the relays", "Check your connection and try again. Your feed will appear here when a relay responds."};
        false -> case Mode of following -> following_empty(); _ -> empty_mode(States) end
    end;
empty_feed(following, []) -> following_empty();
empty_feed(_, []) -> {"Your next discovery", "Finding short videos across Nostr. New posts appear here as relays respond."}.

empty_mode(States) ->
    case lists:member(connecting, States) of
        true -> {"Finding your next discovery", "Connecting to relays and checking new posts. Videos will appear automatically when they are ready."};
        false -> {"Nothing here just yet", "No matching posts in this sample. Explore another feed or refresh to look again."}
    end.
following_empty() -> {"Find your people", "Follow an author from any post to see their work here. Explore Popular to get started."}.

icon(refresh) -> "view-refresh-symbolic";
icon(compose) -> "document-edit-symbolic";
icon(wallet) -> "avatar-default-symbolic";
icon(diagnostics) -> "dialog-information-symbolic";
icon(play) -> "media-playback-start-symbolic";
icon(pause) -> "media-playback-pause-symbolic";
icon(muted) -> "audio-volume-muted-symbolic";
icon(sound) -> "audio-volume-high-symbolic";
icon(previous) -> "go-previous-symbolic";
icon(next) -> "go-next-symbolic";
icon(like) -> "starred-symbolic";
icon(comment) -> "mail-message-new-symbolic";
icon(tip) -> "send-to-symbolic";
icon(follow) -> "list-add-symbolic";
icon(mute) -> "view-conceal-symbolic";
icon(image) -> "go-next-symbolic".
