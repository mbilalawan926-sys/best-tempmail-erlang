%% Disposable email inboxes for automated tests. OTP 25+, nothing outside OTP.
%%
%%   Client = best_tempmail:new(#{api_key => os:getenv("BTM_API_KEY", "")}),
%%   {ok, Inbox} = best_tempmail:create_inbox(Client),
%%   Address = maps:get(<<"address">>, Inbox),
%%   sign_up(Address),
%%   {ok, Code} = best_tempmail:wait_for_code(Client, Address, #{timeout => 60, filters => #{subject => <<"verify">>}}),
%%   ok = best_tempmail:delete_inbox(Client, Address).
%%
%% Every call returns {ok, Value} or {error, Reason}; format_error/1 turns a
%% Reason into readable text.
-module(best_tempmail).

-export([new/0, new/1, describe/1, version/0, format_error/1]).
-export([create_inbox/1, create_inbox/2, create_inboxes/2, create_inboxes/3, get_inbox/2,
         delete_inbox/2, get_domains/1, with_inbox/2, with_inbox/3]).
-export([list_messages/2, list_messages/3, get_message/3, get_otp/3, get_links/3,
         download_attachment/4]).
-export([wait_for_message/2, wait_for_message/3, wait_for_otp/3, wait_for_code/2, wait_for_code/3,
         wait_for_action_url/3, get_usage/1, get_health/1]).
-export([verify_webhook/4, verify_webhook/5, request/5, escape/1]).

-define(VERSION, "1.0.0").
-define(DEFAULT_BASE_URL, "https://api.best-tempmail.com/v1").
-define(MAX_SERVER_WAIT, 50).
-define(POLL_INTERVAL_MS, 2000).
-define(DEFAULT_BACKOFF, 5).   % seconds, when a 429 inside a wait gives no Retry-After
-define(MAX_BACKOFF, 30).      % a longer Retry-After is a real limit: return it
-define(FILTERS, [from, subject, q, to, body, exclude_from, exclude_subject, attachment_name,
                  attachment_type, has_attachments, has_code, has_link, since, until]).
-define(PAGING, [limit, offset, order]).

-opaque client() :: {best_tempmail_client, string(), pos_integer(), fun(() -> binary() | undefined)}.
-type reason() ::
    {api_error, #{status := integer(), message := binary(), request_id := binary() | undefined,
                  retry_after := integer() | undefined, upgrade := binary() | undefined}}
  | {no_message, binary()}
  | {extraction, #{message_id := binary() | undefined, confidence := binary() | undefined}}
  | {invalid_signature, binary()}
  | {transport, term()}
  | {unknown_option, atom()}
  | {bad_option, atom(), term()}.
-export_type([client/0, reason/0]).

%% ------------------------------------------------------------------ client

version() -> ?VERSION.

new() -> new(#{}).

%% Options: api_key, base_url, timeout (one HTTP request, in seconds; keep it
%% above 55, the longest a long poll holds the connection).
%% The key lives inside a closure, so printing the client never shows it.
-spec new(map()) -> client().
new(Opts) ->
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = application:ensure_all_started(ssl),
    Key = case maps:get(api_key, Opts, undefined) of
        undefined -> undefined;
        "" -> undefined;
        <<>> -> undefined;
        K -> unicode:characters_to_binary(K)
    end,
    Base = string:trim(to_list(maps:get(base_url, Opts, ?DEFAULT_BASE_URL)), trailing, "/"),
    {best_tempmail_client, Base, maps:get(timeout, Opts, 90), fun() -> Key end}.

%% A readable description that never contains the key.
describe({best_tempmail_client, Base, _, KeyFun}) ->
    iolist_to_binary(["best_tempmail client ", Base, " key=",
                      case KeyFun() of undefined -> "none"; _ -> "set" end]).

to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) when is_list(L) -> L.

%% Percent-encodes all but unreserved characters, so @ and + survive a path.
-spec escape(iodata()) -> string().
escape(V) ->
    lists:flatten([enc(C) || <<C>> <= unicode:characters_to_binary(V)]).

enc(C) when (C >= $A andalso C =< $Z); (C >= $a andalso C =< $z); (C >= $0 andalso C =< $9);
            C =:= $-; C =:= $.; C =:= $_; C =:= $~ -> C;
enc(C) -> io_lib:format("%~2.16.0B", [C]).

%% ------------------------------------------------------------------ errors

-spec format_error(reason()) -> binary().
format_error({api_error, #{status := S, message := M} = E}) ->
    iolist_to_binary(
      ["best-tempmail: ", integer_to_list(S),
       [[": ", M] || M =/= <<>>],
       [io_lib:format(" (retry after ~ps)", [R]) || R <- [maps:get(retry_after, E)], R =/= undefined],
       [[" (see ", U, ")"] || U <- [maps:get(upgrade, E)], U =/= undefined],
       [[" [request ", R, "]"] || R <- [maps:get(request_id, E)], R =/= undefined]]);
format_error({no_message, T}) -> T;
format_error({extraction, #{text := T}}) -> T;
format_error({invalid_signature, T}) -> T;
format_error({transport, R}) -> iolist_to_binary(io_lib:format("best-tempmail: request failed: ~p", [R]));
format_error({unknown_option, K}) -> iolist_to_binary(io_lib:format("unknown option: ~p", [K]));
format_error({bad_option, K, V}) -> iolist_to_binary(io_lib:format("bad value for ~p: ~p", [K, V]));
format_error(Other) -> iolist_to_binary(io_lib:format("~p", [Other])).

%% -------------------------------------------------------------------- http

%% The plain HTTP layer: {ok, RawBody, Headers} with lowercased header names,
%% or {error, {api_error, ...}} for any non-2xx answer.
-spec request(client(), atom(), string(), [{iodata(), iodata()}], term()) ->
    {ok, binary(), [{string(), string()}]} | {error, reason()}.
request({best_tempmail_client, Base, Timeout, KeyFun}, Method, Path, Query, Body) ->
    Qs = case Query of
        [] -> "";
        _ -> "?" ++ lists:join("&", [escape(K) ++ "=" ++ escape(V) || {K, V} <- Query])
    end,
    Url = lists:flatten([Base, Path, Qs]),
    Headers = [{"accept", "application/json"}, {"user-agent", "best-tempmail-erlang/" ++ ?VERSION}]
        ++ case KeyFun() of undefined -> []; K -> [{"x-api-key", binary_to_list(K)}] end,
    Req = case {Method, Body} of
        {_, undefined} when Method =:= post -> {Url, Headers, "application/json", <<>>};
        {_, undefined} -> {Url, Headers};
        _ -> {Url, Headers, "application/json", best_tempmail_json:encode(Body)}
    end,
    HttpOpts = [{timeout, Timeout * 1000}, {connect_timeout, 15000}, {autoredirect, false}
                | ssl_opts(Url)],
    case httpc:request(Method, Req, HttpOpts, [{body_format, binary}]) of
        {ok, {{_, Code, _}, RH, Raw}} when Code >= 200, Code =< 299 ->
            {ok, Raw, RH};
        {ok, {{_, Code, _}, RH, Raw}} ->
            {error, {api_error, api_error(Code, RH, Raw)}};
        {error, R} ->
            {error, {transport, R}}
    end.

ssl_opts("https://" ++ _) ->
    [{ssl, [{verify, verify_peer}, {cacerts, public_key:cacerts_get()},
            {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}]}];
ssl_opts(_) -> [].

api_error(Code, RH, Raw) ->
    P = case best_tempmail_json:decode(Raw) of
        {ok, M} when is_map(M) -> M;
        _ -> #{}
    end,
    Str = fun(K) -> case maps:get(K, P, undefined) of B when is_binary(B) -> B; _ -> undefined end end,
    Msg = case {Str(<<"error">>), Str(<<"message">>)} of
        {undefined, undefined} ->
            T = string:trim(Raw),
            case byte_size(T) > 200 of true -> <<(binary:part(T, 0, 200))/binary, "...">>; false -> T end;
        {undefined, M2} -> M2;
        {M1, _} -> M1
    end,
    Rid = case Str(<<"request_id">>) of
        undefined -> case lists:keyfind("x-request-id", 1, RH) of {_, V} -> list_to_binary(V); false -> undefined end;
        R -> R
    end,
    Retry = case lists:keyfind("retry-after", 1, RH) of
        {_, RA} -> case string:to_integer(string:trim(RA)) of {N, []} -> N; _ -> undefined end;
        false -> undefined
    end,
    #{status => Code, message => Msg, request_id => Rid, retry_after => Retry, upgrade => Str(<<"upgrade">>)}.

call(C, Method, Path) -> call(C, Method, Path, [], undefined).
call(C, Method, Path, Query, Body) ->
    case request(C, Method, Path, Query, Body) of
        {ok, Raw, _} ->
            case string:trim(Raw) of
                <<>> -> {ok, #{}};
                _ ->
                    case best_tempmail_json:decode(Raw) of
                        {ok, V} -> {ok, V};
                        {error, _} -> {error, {transport, not_json}}
                    end
            end;
        Err -> Err
    end.

path(Parts) -> lists:flatten([["/", P] || P <- Parts]).

%% ----------------------------------------------------------------- inboxes

create_inbox(C) -> create_inbox(C, #{}).

%% Options: username, domain, lifetime_minutes. Returns the inbox map
%% (<<"address">>, <<"created_at">>, <<"expires_at">>, ...).
create_inbox(C, Opts) ->
    Body = maps:from_list([{K, V} || K <- [username, domain, lifetime_minutes],
                                      V <- [maps:get(K, Opts, undefined)],
                                      V =/= undefined, V =/= <<>>, V =/= "", V =/= 0]),
    Body1 = maps:map(fun(_, V) when is_list(V) -> unicode:characters_to_binary(V); (_, V) -> V end, Body),
    case call(C, post, "/inboxes", [], case map_size(Body1) of 0 -> undefined; _ -> Body1 end) of
        {ok, #{<<"address">> := A} = I} when is_binary(A) -> {ok, I};
        {ok, _} -> {error, {transport, no_address}};
        Err -> Err
    end.

create_inboxes(C, Count) -> create_inboxes(C, Count, undefined).
create_inboxes(_, Count, _) when not is_integer(Count); Count < 1; Count > 50 ->
    {error, {bad_option, count, Count}};
create_inboxes(C, Count, Domain) ->
    Body = case Domain of undefined -> #{count => Count}; D -> #{count => Count, domain => unicode:characters_to_binary(D)} end,
    call(C, post, "/inboxes/bulk", [], Body).

get_inbox(C, Address) -> call(C, get, path(["inboxes", escape(Address)])).

%% Deleting an inbox that is already gone is not an error.
delete_inbox(C, Address) ->
    case call(C, delete, path(["inboxes", escape(Address)])) of
        {ok, _} -> ok;
        {error, {api_error, #{status := 404}}} -> ok;
        Err -> Err
    end.

get_domains(C) ->
    case call(C, get, "/domains") of
        {ok, #{<<"domains">> := L}} when is_list(L) -> {ok, L};
        {ok, _} -> {ok, []};
        Err -> Err
    end.

%% Creates an inbox, calls Fun(Inbox), and deletes the inbox afterwards even
%% if Fun crashed. Returns {ok, Fun's result}.
with_inbox(C, Fun) -> with_inbox(C, #{}, Fun).
with_inbox(C, Opts, Fun) ->
    case create_inbox(C, Opts) of
        {ok, #{<<"address">> := A} = I} ->
            try {ok, Fun(I)} after delete_inbox(C, A) end;
        Err -> Err
    end.

%% ---------------------------------------------------------------- messages

build_query(Opts, Allowed) when is_map(Opts) ->
    case [K || K <- maps:keys(Opts), not lists:member(K, Allowed)] of
        [K | _] -> {error, {unknown_option, K}};
        [] ->
            try {ok, [P || K <- Allowed, P <- param(K, maps:get(K, Opts, undefined))]}
            catch throw:{bad, K, V} -> {error, {bad_option, K, V}}
            end
    end.

param(_, undefined) -> [];
param(_, <<>>) -> [];
param(_, "") -> [];
param(K, V) when K =:= has_attachments; K =:= has_code; K =:= has_link ->
    case V of true -> [{atom_to_list(K), "true"}]; false -> [{atom_to_list(K), "false"}]; _ -> throw({bad, K, V}) end;
param(limit, V) when is_integer(V), V >= 1, V =< 200 -> [{"limit", integer_to_list(V)}];
param(offset, V) when is_integer(V), V >= 0, V =< 5000 -> [{"offset", integer_to_list(V)}];
param(order, V) when V =:= newest; V =:= oldest -> [{"order", atom_to_list(V)}];
param(K, V) when (is_binary(V) orelse is_list(V)), K =/= limit, K =/= offset, K =/= order ->
    B = unicode:characters_to_binary(V),
    case string:length(B) > 200 of true -> throw({bad, K, V}); false -> [{atom_to_list(K), B}] end;
param(K, V) -> throw({bad, K, V}).

list_messages(C, Address) -> list_messages(C, Address, #{}).

%% Options map: limit offset order (newest | oldest) from subject q to body
%% exclude_from exclude_subject attachment_name attachment_type
%% has_attachments has_code has_link since until. An unknown key is an
%% error, so a typo never quietly matches everything.
list_messages(C, Address, Opts) ->
    case build_query(Opts, ?PAGING ++ ?FILTERS) of
        {ok, Q} -> call(C, get, path(["inboxes", escape(Address), "messages"]), Q, undefined);
        Err -> Err
    end.

%% The full message (text, html, headers, attachments).
get_message(C, Address, Id) ->
    case call(C, get, path(["inboxes", escape(Address), "messages", escape(Id)])) of
        {ok, #{<<"message">> := M}} -> {ok, M};
        {ok, _} -> {ok, null};
        Err -> Err
    end.

get_otp(C, Address, Id) -> call(C, get, path(["inboxes", escape(Address), "messages", escape(Id), "otp"])).
get_links(C, Address, Id) -> call(C, get, path(["inboxes", escape(Address), "messages", escape(Id), "links"])).

download_attachment(_, _, _, Index) when not is_integer(Index); Index < 0 ->
    {error, {bad_option, index, Index}};
download_attachment(C, Address, Id, Index) ->
    case request(C, get, path(["inboxes", escape(Address), "messages", escape(Id), "attachments",
                               integer_to_list(Index)]), [], undefined) of
        {ok, Raw, _} -> {ok, Raw};
        Err -> Err
    end.

%% ------------------------------------------------------------------- waits

wait_for_message(C, Address) -> wait_for_message(C, Address, #{}).

%% Options: timeout (seconds, default 60), filters (a map of filters).
%% Looks at mail that ALREADY arrived first: the long poll signals mail
%% arriving and cannot see a message that landed before the call. With a
%% filter it polls the listing, because the long poll cannot filter. The
%% timeout is the caller's, across as many requests as it takes.
wait_for_message(C, Address, Opts) ->
    Timeout = maps:get(timeout, Opts, 60),
    case build_query(maps:get(filters, Opts, #{}), ?FILTERS) of
        {error, _} = Err -> Err;
        {ok, Q0} ->
            Filtered = Q0 =/= [],
            Q = Q0 ++ [{"limit", "1"}],
            Base = path(["inboxes", escape(Address)]),
            Start = now_ms(),
            Deadline = Start + round(Timeout * 1000),
            case attempt(C, Base ++ "/messages", Q, Deadline) of
                {ok, #{<<"messages">> := [M | _]}} -> {ok, M};
                {ok, _} -> wait_loop(C, Address, Base, Q, Filtered, Start, Deadline);
                busy -> wait_loop(C, Address, Base, Q, Filtered, Start, Deadline);
                Err -> Err
            end
    end.

%% A short 429 inside a wait (for example too many waits open on one key)
%% means "try again in a moment", not "give up". Longer limits are returned.
%% Gives busy after pausing when the server said it is busy.
attempt(C, Path, Q, Deadline) ->
    case call(C, get, Path, Q, undefined) of
        {error, {api_error, #{status := 429, retry_after := RA}}} = Err ->
            Pause = case RA of undefined -> ?DEFAULT_BACKOFF; _ -> RA end,
            case Pause =< ?MAX_BACKOFF of
                true ->
                    timer:sleep(max(0, min(Deadline - now_ms(), Pause * 1000))),
                    busy;
                false -> Err
            end;
        Other -> Other
    end.

wait_loop(C, Address, Base, Q, Filtered, Start, Deadline) ->
    Now = now_ms(),
    if
        Now >= Deadline ->
            {error, {no_message, iolist_to_binary(
                io_lib:format("best-tempmail: no matching message arrived at ~ts within ~.1fs",
                              [Address, (Now - Start) / 1000]))}};
        Filtered ->
            timer:sleep(min(Deadline - Now, ?POLL_INTERVAL_MS)),
            case attempt(C, Base ++ "/messages", Q, Deadline) of
                {ok, #{<<"messages">> := [M | _]}} -> {ok, M};
                {ok, _} -> wait_loop(C, Address, Base, Q, Filtered, Start, Deadline);
                busy -> wait_loop(C, Address, Base, Q, Filtered, Start, Deadline);
                Err -> Err
            end;
        true ->
            Secs = max(1, min(?MAX_SERVER_WAIT, ceil_div(Deadline - Now, 1000))),
            case attempt(C, Base ++ "/wait", [{"timeout", integer_to_list(Secs)}], Deadline) of
                busy -> wait_loop(C, Address, Base, Q, Filtered, Start, Deadline);
                {ok, #{<<"timed_out">> := true}} -> wait_loop(C, Address, Base, Q, Filtered, Start, Deadline);
                {ok, #{<<"message">> := M}} when is_map(M) -> {ok, M};
                {ok, _} -> wait_loop(C, Address, Base, Q, Filtered, Start, Deadline);
                Err -> Err
            end
    end.

now_ms() -> erlang:monotonic_time(millisecond).
ceil_div(A, B) -> (A + B - 1) div B.

wait_for_otp(C, Address, Opts) ->
    case wait_for_message(C, Address, Opts) of
        {ok, #{<<"id">> := Id}} -> get_otp(C, Address, Id);
        Err -> Err
    end.

wait_for_code(C, Address) -> wait_for_code(C, Address, #{}).

%% Returns an extraction error rather than an empty code.
wait_for_code(C, Address, Opts) ->
    case wait_for_otp(C, Address, Opts) of
        {ok, #{<<"code">> := Code}} when is_binary(Code), Code =/= <<>> -> {ok, Code};
        {ok, R} ->
            extraction(R, "no verification code could be extracted from it");
        Err -> Err
    end.

wait_for_action_url(C, Address, Opts) ->
    case wait_for_message(C, Address, Opts) of
        {ok, #{<<"id">> := Id}} ->
            case get_links(C, Address, Id) of
                {ok, #{<<"action_url">> := U}} when is_binary(U), U =/= <<>> -> {ok, U};
                {ok, L} -> extraction(L, "no clear call-to-action link was found in it");
                Err -> Err
            end;
        Err -> Err
    end.

extraction(R, What) ->
    Mid = case maps:get(<<"message_id">>, R, undefined) of B when is_binary(B) -> B; _ -> undefined end,
    Conf = case maps:get(<<"confidence">>, R, undefined) of B2 when is_binary(B2) -> B2; _ -> undefined end,
    Text = iolist_to_binary(io_lib:format("best-tempmail: message ~ts arrived but ~s",
                                          [case Mid of undefined -> <<"?">>; _ -> Mid end, What])),
    {error, {extraction, #{message_id => Mid, confidence => Conf, text => Text}}}.

get_usage(C) -> call(C, get, "/usage").
get_health(C) -> call(C, get, "/health").

%% ---------------------------------------------------------------- webhooks

verify_webhook(Secret, Timestamp, Signature, Body) ->
    verify_webhook(Secret, Timestamp, Signature, Body, 300).

%% Verifies a webhook delivery: {ok, Event} or {error, {invalid_signature, _}}.
%% Body MUST be the raw bytes as received. Tolerance 0 skips the replay
%% check (tests only).
verify_webhook(Secret, Timestamp, Signature, Body, Tolerance) ->
    S = iolist_to_binary(Secret),
    Ts = iolist_to_binary(Timestamp),
    Sig = iolist_to_binary(Signature),
    B = iolist_to_binary(Body),
    Bad = fun(T) -> {error, {invalid_signature, T}} end,
    if
        S =:= <<>> -> Bad(<<"best-tempmail: a signing secret is required">>);
        Ts =:= <<>>; Sig =:= <<>> -> Bad(<<"best-tempmail: missing timestamp or signature">>);
        true ->
            Provided = string:trim(case binary:split(Sig, <<",">>) of [_, P] -> P; [P] -> P end),
            Expected = base64:encode(crypto:mac(hmac, sha256, S, <<Ts/binary, ".", B/binary>>)),
            case byte_size(Provided) =:= byte_size(Expected)
                 andalso crypto:hash_equals(Provided, Expected) of
                false -> Bad(<<"best-tempmail: webhook signature does not match">>);
                true ->
                    case check_time(Ts, Tolerance) of
                        ok ->
                            case best_tempmail_json:decode(B) of
                                {ok, Ev} -> {ok, Ev};
                                _ -> Bad(<<"best-tempmail: body is not JSON">>)
                            end;
                        {error, T} -> Bad(T)
                    end
            end
    end.

check_time(_, 0) -> ok;
check_time(Ts, Tolerance) ->
    case string:to_integer(Ts) of
        {N, <<>>} ->
            case abs(erlang:system_time(second) - N) =< Tolerance of
                true -> ok;
                false -> {error, <<"best-tempmail: timestamp outside the tolerance">>}
            end;
        _ -> {error, <<"best-tempmail: timestamp is not a unix time">>}
    end.
