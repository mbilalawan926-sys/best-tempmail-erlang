%% Small JSON codec so the library needs nothing outside OTP (OTP 27 has
%% json, but OTP 25 and 26 are still common).
%%
%% Decoding: objects -> maps with binary keys, arrays -> lists, strings ->
%% UTF-8 binaries, null -> null, true/false -> booleans.
%% Encoding: maps (atom or binary keys), lists, binaries, integers, floats,
%% true, false, null.
-module(best_tempmail_json).
-export([encode/1, decode/1]).

%% ------------------------------------------------------------------ encode

-spec encode(term()) -> binary().
encode(T) -> iolist_to_binary(enc(T)).

enc(null) -> <<"null">>;
enc(true) -> <<"true">>;
enc(false) -> <<"false">>;
enc(I) when is_integer(I) -> integer_to_binary(I);
enc(F) when is_float(F) -> float_to_binary(F, [short]);
enc(B) when is_binary(B) -> enc_str(B);
enc(A) when is_atom(A) -> enc_str(atom_to_binary(A, utf8));
enc(M) when is_map(M) ->
    Pairs = [[enc_key(K), $:, enc(V)] || {K, V} <- lists:sort(maps:to_list(M))],
    [${, lists:join($,, Pairs), $}];
enc(L) when is_list(L) -> [$[, lists:join($,, [enc(X) || X <- L]), $]].

enc_key(K) when is_atom(K) -> enc_str(atom_to_binary(K, utf8));
enc_key(K) when is_binary(K) -> enc_str(K).

enc_str(B) -> [$", [esc(C) || <<C>> <= B], $"].

esc($") -> <<"\\\"">>;
esc($\\) -> <<"\\\\">>;
esc($\n) -> <<"\\n">>;
esc($\r) -> <<"\\r">>;
esc($\t) -> <<"\\t">>;
esc(C) when C < 16#20 -> io_lib:format("\\u~4.16.0b", [C]);
esc(C) -> C.

%% ------------------------------------------------------------------ decode

-spec decode(binary()) -> {ok, term()} | {error, invalid_json}.
decode(Bin) ->
    try
        {V, Rest} = value(ws(Bin)),
        <<>> = ws(Rest),
        {ok, V}
    catch
        _:_ -> {error, invalid_json}
    end.

ws(<<C, R/binary>>) when C =:= $\s; C =:= $\t; C =:= $\n; C =:= $\r -> ws(R);
ws(B) -> B.

value(<<${, R/binary>>) -> object(ws(R), #{});
value(<<$[, R/binary>>) -> array(ws(R), []);
value(<<$", R/binary>>) -> string(R, []);
value(<<"true", R/binary>>) -> {true, R};
value(<<"false", R/binary>>) -> {false, R};
value(<<"null", R/binary>>) -> {null, R};
value(B) -> number(B).

object(<<$}, R/binary>>, M) when map_size(M) =:= 0 -> {M, R};
object(<<$", R/binary>>, M) ->
    {K, R1} = string(R, []),
    <<$:, R2/binary>> = ws(R1),
    {V, R3} = value(ws(R2)),
    M1 = M#{K => V},
    case ws(R3) of
        <<$,, R4/binary>> -> object(ws(R4), M1);
        <<$}, R4/binary>> -> {M1, R4}
    end.

array(<<$], R/binary>>, []) -> {[], R};
array(B, Acc) ->
    {V, R} = value(B),
    case ws(R) of
        <<$,, R1/binary>> -> array(ws(R1), [V | Acc]);
        <<$], R1/binary>> -> {lists:reverse([V | Acc]), R1}
    end.

string(<<$", R/binary>>, Acc) -> {unicode:characters_to_binary(lists:reverse(Acc)), R};
string(<<$\\, $u, H:4/binary, R/binary>>, Acc) ->
    Code = binary_to_integer(H, 16),
    case {Code >= 16#D800 andalso Code =< 16#DBFF, R} of
        {true, <<$\\, $u, L:4/binary, R1/binary>>} ->
            Low = binary_to_integer(L, 16),
            string(R1, [16#10000 + ((Code - 16#D800) bsl 10) + (Low - 16#DC00) | Acc]);
        _ ->
            string(R, [Code | Acc])
    end;
string(<<$\\, C, R/binary>>, Acc) ->
    Ch = case C of
        $n -> $\n; $r -> $\r; $t -> $\t; $b -> $\b; $f -> $\f;
        $/ -> $/; $\\ -> $\\; $" -> $"
    end,
    string(R, [Ch | Acc]);
string(B, Acc) ->
    %% Copy a run of ordinary UTF-8 bytes at once.
    {Run, R} = run(B, 0),
    string(R, [unicode:characters_to_list(Run) | Acc]).

run(B, N) ->
    case B of
        <<_:N/binary, C, _/binary>> when C =/= $", C =/= $\\ -> run(B, N + 1);
        <<Run:N/binary, R/binary>> when N > 0 -> {Run, R}
    end.

number(B) ->
    {Num, R} = num_chars(B, 0),
    case binary:match(Num, [<<".">>, <<"e">>, <<"E">>]) of
        nomatch -> {binary_to_integer(Num), R};
        _ ->
            Fixed = case binary:match(Num, <<".">>) of
                nomatch ->
                    [M, E] = binary:split(Num, [<<"e">>, <<"E">>]),
                    <<M/binary, ".0e", E/binary>>;
                _ -> Num
            end,
            {binary_to_float(Fixed), R}
    end.

num_chars(B, N) ->
    case B of
        <<_:N/binary, C, _/binary>> when (C >= $0 andalso C =< $9); C =:= $-; C =:= $+;
                                         C =:= $.; C =:= $e; C =:= $E ->
            num_chars(B, N + 1);
        <<Num:N/binary, R/binary>> when N > 0 -> {Num, R}
    end.
