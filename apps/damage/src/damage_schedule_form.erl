%% Translate curl form submissions to ordinary Schedule V2 specifications.
-module(damage_schedule_form).
-license("Apache-2.0").
-export([spec/2]).

-define(MAX_FEATURE_BYTES, 65536).
-define(DEFAULT_CRON, <<"0 9 * * *">>).

-spec spec(list(), binary()) -> {ok, map()} | {error, atom()}.
spec(Fields, Owner) when is_list(Fields), is_binary(Owner), byte_size(Owner) > 0 ->
    try
        Form = lists:foldl(fun add_field/2, #{}, Fields),
        Options = maps:with([cron_spec, window_days, lock_amount, request_id], Form),
        case Form of
            #{feature := _, template_id := _} -> invalid(choose_feature_or_template);
            #{feature := _, params := _} -> invalid(params_require_template);
            #{feature := Feature} ->
                Defaults = #{feature => Feature, cron_spec => ?DEFAULT_CRON,
                    timezone => <<"UTC">>, window_days => 7},
                {ok, maps:merge(Defaults, Options)};
            #{template_id := Id} ->
                template_spec(Id, maps:get(params, Form, #{}), Options, Owner);
            _ -> invalid(choose_feature_or_template)
        end
    catch
        throw:{invalid_form, Reason} -> {error, Reason}
    end;
spec(_, _) -> {error, invalid_schedule_form}.

add_field({Key, Raw}, Form) when is_binary(Key), is_binary(Raw) ->
    {Field, Value} = field(Key, Raw),
    case maps:is_key(Field, Form) of
        true -> invalid(duplicate_schedule_field);
        false -> Form#{Field => Value}
    end;
add_field(_, _) -> invalid(invalid_schedule_field).

field(<<"feature">>, Raw) -> {feature, feature(Raw)};
field(<<"template_id">>, Id) when byte_size(Id) > 0 -> {template_id, Id};
field(<<"params">>, Raw) ->
    try jsx:decode(Raw, [return_maps, strict]) of
        Params when is_map(Params) -> {params, Params};
        _ -> invalid(invalid_template_parameters)
    catch error:_ -> invalid(invalid_template_parameters) end;
field(<<"cron_spec">>, Raw) when byte_size(Raw) =< 512 ->
    case damage_schedule_v2_cron:parse(Raw) of
        {ok, _} -> {cron_spec, iolist_to_binary(lists:join(<<" ">>,
            binary:split(string:trim(Raw), [<<" ">>, <<"\t">>], [global, trim_all])))};
        {error, _} -> invalid(invalid_cron)
    end;
field(<<"cron_spec">>, _) -> invalid(invalid_cron);
field(<<"days">>, Raw) ->
    Days = positive_integer(Raw, invalid_window_days),
    case Days =< 366 of
        true -> {window_days, Days};
        false -> invalid(invalid_window_days)
    end;
field(<<"lock_amount">>, Raw) -> {lock_amount, positive_integer(Raw, invalid_lock_amount)};
field(<<"request_id">>, Id) when byte_size(Id) > 0, byte_size(Id) =< 128 -> {request_id, Id};
field(<<"request_id">>, _) -> invalid(invalid_request_id);
field(_, _) -> invalid(invalid_schedule_field).

positive_integer(Raw, Error) when byte_size(Raw) > 0, byte_size(Raw) =< 78 ->
    case re:run(Raw, <<"\\A[0-9]+\\z">>, [{capture, none}]) of
        match ->
            case binary_to_integer(Raw) of
                N when N > 0 -> N;
                _ -> invalid(Error)
            end;
        nomatch -> invalid(Error)
    end;
positive_integer(_, Error) -> invalid(Error).

feature(Raw) when is_binary(Raw), byte_size(Raw) =< ?MAX_FEATURE_BYTES ->
    case unicode:characters_to_binary(Raw, utf8, utf8) of
        Raw ->
            case string:trim(Raw) of
                <<>> -> invalid(invalid_feature);
                _ -> Raw
            end;
        _ -> invalid(invalid_feature)
    end;
feature(_) -> invalid(invalid_feature).

template_spec(Id, Params, Options, Owner) ->
    case damage_schedule_templates:render(Id, Params, Owner) of
        {ok, Draft} ->
            Source = feature(maps:get(feature, Draft)),
            Defaults = maps:with([cron_spec, timezone, window_days], Draft),
            Spec = maps:merge(Defaults#{feature => Source}, Options),
            case maps:is_key(request_id, Spec) of
                true -> {ok, Spec};
                false ->
                    %% The operator may replace the deployed template. An identical
                    %% form must conflict with its old digest instead of funding it twice.
                    Key = crypto:hash(sha256, term_to_binary({Id, Params, Options}, [deterministic])),
                    {ok, Spec#{request_id => <<"template-", (binary:encode_hex(Key))/binary>>}}
            end;
        {error, Reason} -> {error, Reason}
    end.

invalid(Reason) -> throw({invalid_form, Reason}).
