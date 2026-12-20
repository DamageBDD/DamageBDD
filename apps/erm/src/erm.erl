-module(erm).
-author("Steven Joseph <steven@stevenjoseph.in>").

-copyright("Steven Joseph <steven@stevenjoseph.in>").

-license("Apache-2.0").

-export([ask_password/1]).

%% Damage setup treats skipped prompts as optional settings.
-spec ask_password(unicode:chardata()) -> binary() | undefined.
ask_password(Prompt) ->
    try erm_askpass:ask_password(Prompt)
    catch
        error:{user_cancelled, password} -> undefined;
        error:{no_user_input_available, password} -> undefined
    end.
