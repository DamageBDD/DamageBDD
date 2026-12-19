%% Lossless Erlang form boundaries for a three-way merge. Never preprocess,
%% follow includes, load parse transforms or evaluate code. The scanner interns
%% atoms, so parse external source in a disposable VM, outside a running node.
-module(ecai_merge_forms).
-export([split/1, module/1]).

-type key() :: {function, atom(), non_neg_integer()} |
               {attribute, atom(), pos_integer()} | footer.
-type forms() :: [{key(), binary()}].
-export_type([key/0, forms/0]).

-spec split(binary()) -> {ok, forms()} | {error, term()}.
split(Bin) when is_binary(Bin) ->
    try
        {Prefix, Chars} = source(Bin),
        case erl_scan:string(Chars, 1, [return, text]) of
            {ok, Tokens, _} ->
                Raw = partition(Tokens, [], [Prefix], []),
                Forms = number(group(Raw), #{}, []),
                %% Refuse scanner normalization on any OTP version.
                case iolist_to_binary([B || {_, B} <- Forms]) of
                    Bin -> {ok, Forms};
                    _ -> {error, source_not_lossless}
                end;
            {error, {Line, _, _}, _} -> {error, {scan_error, Line}}
        end
    catch
        throw:{conflict, Why} -> {error, Why};
        error:system_limit -> {error, scanner_limit};
        error:_ -> {error, unsupported_syntax}
    end;
split(_) -> {error, invalid_source}.

%% split/1 also accepts fragments. A complete merge requires exactly one
%% literal module declaration, even when the input comes from a fragment.
-spec module(forms()) -> {ok, atom()} | {error, term()}.
module(Forms) ->
    case [Bin || {{attribute, module, _}, Bin} <- Forms] of
        [Bin] ->
            try
                {_, Chars} = source(Bin),
                {ok, Tokens, _} = erl_scan:string(Chars),
                {ok, {attribute, _, module, Name}} = erl_parse:parse_form(Tokens),
                true = is_atom(Name),
                {ok, Name}
            catch _:_ -> {error, invalid_module} end;
        [] -> {error, missing_module};
        _ -> {error, duplicate_module}
    end.

source(<<16#EF,16#BB,16#BF, Rest/binary>>) -> {[16#FEFF], chars(Rest)};
source(Bin) -> {[], chars(Bin)}.

chars(Bin) ->
    case epp:read_encoding_from_binary(Bin) of
        latin1 -> reject(unsupported_encoding);
        _ ->
            case unicode:characters_to_list(Bin) of
                Chars when is_list(Chars) -> Chars;
                _ -> reject(invalid_utf8)
            end
    end.

%% erl_scan may consume one whitespace character with a terminating dot.
%% Keep it with the *next* form, together with its comments and blank lines.
partition([{dot, _} = Dot | Rest], Tokens, Text, Acc) ->
    [$. | Tail] = erl_scan:text(Dot),
    B = bytes(["." | Text]),
    Key = classify(lists:reverse([Dot | Tokens])),
    partition(Rest, [], [Tail], [{Key, B} | Acc]);
partition([T | Rest], Tokens, Text, Acc) ->
    NewTokens = case erl_scan:category(T) of
        white_space -> Tokens;
        comment -> Tokens;
        _ -> [T | Tokens]
    end,
    partition(Rest, NewTokens, [erl_scan:text(T) | Text], Acc);
partition([], [], Text, Acc) -> lists:reverse([{footer, bytes(Text)} | Acc]);
partition([], _, _, _) -> reject(unterminated_form).

bytes(Text) -> unicode:characters_to_binary(lists:reverse(Text)).

classify([{'-', _}, {atom, _, Name} | Tail] = Tokens) ->
    case Name of
        ifdef -> named_directive(open, Tail);
        ifndef -> named_directive(open, Tail);
        'else' -> directive(otherwise, Tail); % pre-OTP 27 scanner
        elif -> directive(elif, Tail);
        endif -> directive(close, Tail);
        define -> definition(Tail);
        undef -> named_directive({attribute, undef}, Tail);
        module -> parsed(Tokens);
        _ -> parsed(mask(Tokens))
    end;
classify([{'-', _}, {'if', _} | Tail]) -> directive(open, Tail);
classify([{'-', _}, {'else', _} | Tail]) -> directive(otherwise, Tail);
classify([{atom, _, _}, {'(', _} | _] = Tokens) -> parsed(mask(Tokens));
classify(_) -> reject(unsupported_form).

parsed(Tokens) ->
    case erl_parse:parse_form(Tokens) of
        {ok, {function, _, Name, Arity, Clauses}} ->
            %% A macro that expands to several arguments can change arity.
            lists:foreach(fun({clause, _, Args, _, _}) ->
                lists:any(fun generated/1, Args) andalso reject(macro_in_function_head)
            end, Clauses),
            {function, Name, Arity};
        {ok, {attribute, _, module, Name}} when not is_atom(Name) -> reject(invalid_module);
        {ok, {attribute, _, Name, _}} -> {attribute, Name};
        {error, {Loc, _, _}} -> reject({syntax_error, erl_anno:line(Loc)});
        _ -> reject(unsupported_form)
    end.

generated(Ast) ->
    erl_parse:fold_anno(fun(A, Found) -> Found orelse erl_anno:generated(A) end,
                        false, Ast).

%% Treat simple macros in expressions as placeholders. This is only for
%% parsing. All returned text is original, including macro arguments.
mask([{'?', A}, {Kind, _, _} | Rest]) when Kind =:= var; Kind =:= atom ->
    [{atom, erl_anno:set_generated(true, A), ecai_merge_macro} | mask(Rest)];
mask([T | Rest]) -> [T | mask(Rest)];
mask([]) -> [].

named_directive(Kind, [{'(', _}, {Tag, _, _}, {')', _}, {dot, _}])
  when Tag =:= atom; Tag =:= var -> Kind;
named_directive(_, _) -> reject(bad_directive).

%% Macro definitions are opaque. Check the header and parentheses without
%% interpreting the body. A body need not be a complete expression.
definition([{'(', _}, {Tag, _, _} | Rest]) when Tag =:= atom; Tag =:= var ->
    Body = case Rest of
        [{',', _} | B] -> B;
        [{'(', _} | Args] -> macro_args(Args);
        _ -> reject(bad_define)
    end,
    wrapped(Body, 1),
    {attribute, define};
definition(_) -> reject(bad_define).

macro_args([{')', _}, {',', _} | Rest]) -> Rest;
macro_args([{var, _, _}, {')', _}, {',', _} | Rest]) -> Rest;
macro_args([{var, _, _}, {',', _}, {var, _, _} = Next | Rest]) -> macro_args([Next | Rest]);
macro_args(_) -> reject(bad_define).

directive(Kind, [{dot, _}]) when Kind =:= close; Kind =:= otherwise -> Kind;
directive(Kind, [{'(', _}, {')', _}, {dot, _}]) when Kind =:= open; Kind =:= elif ->
    reject(bad_directive);
directive(Kind, [{'(', _} | Tail]) when Kind =:= open; Kind =:= elif ->
    wrapped(Tail, 1),
    Kind;
directive(_, _) -> reject(bad_directive).

wrapped([{')', _}, {dot, _}], 1) -> ok;
wrapped([{')', _} | _], 1) -> reject(bad_directive);
wrapped([{'(', _} | Rest], N) -> wrapped(Rest, N + 1);
wrapped([{')', _} | Rest], N) -> wrapped(Rest, N - 1);
wrapped([_ | Rest], N) -> wrapped(Rest, N);
wrapped([], _) -> reject(bad_directive).

%% Preserve a complete conditional attribute block as one opaque form.
%% Never treat exports hidden behind -ifdef as unconditional exports.
group([{open, B} | Rest]) ->
    {Block, Tail} = conditional(Rest, [B], false),
    [{{attribute, conditional}, Block} | group(Tail)];
group([{K, _} | _]) when K =:= close; K =:= otherwise; K =:= elif ->
    reject(unbalanced_conditionals);
group([Entry | Rest]) -> [Entry | group(Rest)];
group([]) -> [].

conditional([{close, B} | Rest], Acc, _) ->
    {iolist_to_binary(lists:reverse([B | Acc])), Rest};
conditional([{{attribute, Name}, B} | Rest], Acc, Else) when Name =/= module ->
    conditional(Rest, [B | Acc], Else);
conditional([{otherwise, B} | Rest], Acc, false) -> conditional(Rest, [B | Acc], true);
conditional([{elif, B} | Rest], Acc, false) -> conditional(Rest, [B | Acc], false);
conditional([{footer, _}], _, _) -> reject(unbalanced_conditionals);
conditional(_, _, _) -> reject(ambiguous_conditionals).

number([{{attribute, A}, B} | Rest], Seen, Acc) ->
    Counter = {attribute, A},
    N = maps:get(Counter, Seen, 0) + 1,
    A =:= module andalso N > 1 andalso reject(duplicate_module),
    number(Rest, Seen#{Counter => N}, [{{attribute, A, N}, B} | Acc]);
number([{K, B} | Rest], Seen, Acc) ->
    maps:is_key(K, Seen) andalso reject({duplicate_form, K}),
    number(Rest, Seen#{K => true}, [{K, B} | Acc]);
number([], _, Acc) -> lists:reverse(Acc).

reject(Why) -> throw({conflict, Why}).
