%% Needs test/mock_server.py running: python3 test/mock_server.py 8765 &
%% then: rebar3 eunit
-module(best_tempmail_tests).
-include_lib("eunit/include/eunit.hrl").

-define(ADDR, <<"nepu+signup@linsal.site">>).
-define(KEY, <<"test-key-0000">>).

mock() -> os:getenv("BTM_MOCK_URL", "http://127.0.0.1:8765").
client() -> best_tempmail:new(#{api_key => ?KEY, base_url => mock() ++ "/v1"}).
ctl() -> best_tempmail:new(#{base_url => mock()}).

reset(Routes) ->
    {ok, _, _} = best_tempmail:request(ctl(), post, "/__mock/reset", [], #{routes => Routes}),
    ok.

requests() ->
    {ok, Raw, _} = best_tempmail:request(ctl(), get, "/__mock/requests", [], undefined),
    {ok, L} = best_tempmail_json:decode(Raw),
    L.

is_wait(R) -> lists:suffix("/wait", binary_to_list(maps:get(<<"path">>, R))).
waited() -> length([R || R <- requests(), is_wait(R)]).

route(M, Suffix, Rs) -> #{method => M, path_suffix => Suffix, responses => Rs}.
js(S, B) -> #{status => S, json => B}.
js(S, B, H) -> #{status => S, json => B, headers => H}.
txt(S, T) -> #{status => S, text => T}.
txt(S, T, H) -> #{status => S, text => T, headers => H}.

summary() ->
    #{id => <<"m1">>, from => <<"Shop <no@shop.com>">>, subject => <<"Your code">>,
      date => <<"2026-12-27T10:00:00.000Z">>, has_attachments => false, to => ?ADDR}.

listing(Ms) -> js(200, #{messages => Ms, has_more => false, scanned => length(Ms), scan_limit_reached => false}).

refuse(Ms) ->
    reset([route(<<"GET">>, <<"/wait">>, [txt(500, <<"this mock refuses the long poll">>)]),
           route(<<"GET">>, <<"/otp">>, [js(200, #{message_id => <<"m1">>, code => <<"482913">>, confidence => <<"high">>})]),
           route(<<"GET">>, <<"/messages">>, [listing(Ms)])]).

t(Fun) -> {timeout, 30, Fun}.

create_inbox_body_test_() -> t(fun() ->
    reset([route(<<"POST">>, <<"/inboxes">>, [js(201, #{address => <<"a@b.site">>})])]),
    C = client(),
    {ok, #{<<"address">> := <<"a@b.site">>}} = best_tempmail:create_inbox(C),
    {ok, _} = best_tempmail:create_inbox(C, #{domain => <<"linsal.site">>, lifetime_minutes => 60}),
    [R1, R2 | _] = requests(),
    ?assertEqual(<<>>, maps:get(<<"body">>, R1)),
    ?assertEqual({ok, #{<<"domain">> => <<"linsal.site">>, <<"lifetime_minutes">> => 60}},
                 best_tempmail_json:decode(maps:get(<<"body">>, R2)))
end).

plus_address_path_test_() -> t(fun() ->
    reset([route(<<"GET">>, <<"">>, [js(200, #{address => ?ADDR})])]),
    {ok, _} = best_tempmail:get_inbox(client(), ?ADDR),
    [R | _] = requests(),
    ?assertEqual(<<"/v1/inboxes/nepu%2Bsignup%40linsal.site">>, maps:get(<<"raw_path">>, R))
end).

delete_test_() -> t(fun() ->
    reset([route(<<"DELETE">>, <<"">>, [js(404, #{error => <<"gone">>})])]),
    ok = best_tempmail:delete_inbox(client(), ?ADDR),
    reset([route(<<"DELETE">>, <<"">>, [js(500, #{error => <<"boom">>})])]),
    {error, {api_error, #{status := 500}}} = best_tempmail:delete_inbox(client(), ?ADDR)
end).

list_filters_test_() -> t(fun() ->
    reset([route(<<"GET">>, <<"/messages">>, [listing([])])]),
    {ok, _} = best_tempmail:list_messages(client(), ?ADDR, #{
        limit => 20, offset => 40, order => oldest, from => <<"github">>, subject => <<"verify">>,
        q => <<"confirm">>, to => <<"+signup">>, body => <<"click">>, exclude_from => <<"news">>,
        exclude_subject => <<"welcome">>, attachment_name => <<"invoice">>, attachment_type => <<"pdf">>,
        has_attachments => false, has_code => true, has_link => false,
        since => <<"2026-12-27T10:00:00Z">>, until => <<"2026-12-28T00:00:00Z">>}),
    [R | _] = requests(),
    ?assertEqual(#{<<"limit">> => <<"20">>, <<"offset">> => <<"40">>, <<"order">> => <<"oldest">>,
                   <<"from">> => <<"github">>, <<"subject">> => <<"verify">>, <<"q">> => <<"confirm">>,
                   <<"to">> => <<"+signup">>, <<"body">> => <<"click">>, <<"exclude_from">> => <<"news">>,
                   <<"exclude_subject">> => <<"welcome">>, <<"attachment_name">> => <<"invoice">>,
                   <<"attachment_type">> => <<"pdf">>, <<"has_attachments">> => <<"false">>,
                   <<"has_code">> => <<"true">>, <<"has_link">> => <<"false">>,
                   <<"since">> => <<"2026-12-27T10:00:00Z">>, <<"until">> => <<"2026-12-28T00:00:00Z">>},
                 maps:get(<<"query">>, R)),
    ?assertEqual({error, {unknown_option, frmo}}, best_tempmail:list_messages(client(), ?ADDR, #{frmo => <<"x">>})),
    {error, {bad_option, limit, 0}} = best_tempmail:list_messages(client(), ?ADDR, #{limit => 0}),
    {error, {bad_option, has_code, <<"yes">>}} = best_tempmail:list_messages(client(), ?ADDR, #{has_code => <<"yes">>})
end).

get_message_test_() -> t(fun() ->
    reset([route(<<"GET">>, <<"/m1">>, [js(200, #{success => true, message => #{id => <<"m1">>, text => <<"hi">>,
        attachments => [#{index => 0, filename => <<"a.pdf">>, mime => <<"application/pdf">>, size => 1234,
                          downloadable => false, requires_plan => <<"pro">>}]}})])]),
    {ok, M} = best_tempmail:get_message(client(), ?ADDR, <<"m1">>),
    ?assertEqual(<<"hi">>, maps:get(<<"text">>, M)),
    [A] = maps:get(<<"attachments">>, M),
    ?assertEqual(<<"application/pdf">>, maps:get(<<"mime">>, A))
end).

guard_test_() -> t(fun() ->
    refuse([]),
    {error, {api_error, #{status := 500}}} = best_tempmail:wait_for_message(client(), ?ADDR, #{timeout => 1})
end).

already_arrived_message_test_() -> t(fun() ->
    refuse([summary()]),
    {ok, #{<<"id">> := <<"m1">>}} = best_tempmail:wait_for_message(client(), ?ADDR, #{timeout => 5}),
    ?assertEqual(0, waited())
end).

already_arrived_code_test_() -> t(fun() ->
    refuse([summary()]),
    ?assertEqual({ok, <<"482913">>}, best_tempmail:wait_for_code(client(), ?ADDR, #{timeout => 5})),
    ?assertEqual(0, waited())
end).

unfiltered_long_poll_test_() -> t(fun() ->
    reset([route(<<"GET">>, <<"/wait">>, [js(200, #{message => summary()})]),
           route(<<"GET">>, <<"/messages">>, [listing([])])]),
    {ok, #{<<"id">> := <<"m1">>}} = best_tempmail:wait_for_message(client(), ?ADDR, #{timeout => 5}),
    [W] = [R || R <- requests(), is_wait(R)],
    ?assertEqual(<<"5">>, maps:get(<<"timeout">>, maps:get(<<"query">>, W)))
end).

filtered_never_long_polls_test_() -> t(fun() ->
    reset([route(<<"GET">>, <<"/wait">>, [txt(500, <<"no">>)]),
           route(<<"GET">>, <<"/messages">>, [listing([]), listing([summary()])])]),
    {ok, #{<<"id">> := <<"m1">>}} = best_tempmail:wait_for_message(client(), ?ADDR,
        #{timeout => 10, filters => #{subject => <<"code">>, has_code => true}}),
    Q = maps:get(<<"query">>, lists:last(requests())),
    ?assertEqual(<<"code">>, maps:get(<<"subject">>, Q)),
    ?assertEqual(<<"true">>, maps:get(<<"has_code">>, Q)),
    ?assertEqual(<<"1">>, maps:get(<<"limit">>, Q)),
    ?assertEqual(0, waited())
end).

timeout_honoured_test_() -> t(fun() ->
    reset([route(<<"GET">>, <<"/wait">>, [js(200, #{message => null, timed_out => true})]),
           route(<<"GET">>, <<"/messages">>, [listing([])])]),
    T0 = erlang:monotonic_time(millisecond),
    {error, {no_message, _}} = best_tempmail:wait_for_message(client(), ?ADDR, #{timeout => 2.5}),
    ?assert(erlang:monotonic_time(millisecond) - T0 >= 2400),
    ?assert(waited() > 1)
end).

busy_backoff_test_() -> t(fun() ->
    reset([route(<<"GET">>, <<"/wait">>, [js(429, #{error => <<"Too many concurrent wait requests.">>}, #{<<"Retry-After">> => <<"1">>}),
                                          js(200, #{message => summary()})]),
           route(<<"GET">>, <<"/messages">>, [listing([])])]),
    T0 = erlang:monotonic_time(millisecond),
    {ok, #{<<"id">> := <<"m1">>}} = best_tempmail:wait_for_message(client(), ?ADDR, #{timeout => 10}),
    ?assert(erlang:monotonic_time(millisecond) - T0 >= 900),
    ?assertEqual(2, waited()),
    reset([route(<<"GET">>, <<"/wait">>, [js(429, #{error => <<"Daily limit reached.">>}, #{<<"Retry-After">> => <<"3600">>})]),
           route(<<"GET">>, <<"/messages">>, [listing([])])]),
    T1 = erlang:monotonic_time(millisecond),
    {error, {api_error, #{status := 429}}} = best_tempmail:wait_for_message(client(), ?ADDR, #{timeout => 10}),
    ?assert(erlang:monotonic_time(millisecond) - T1 < 2000)
end).

extraction_test_() -> t(fun() ->
    reset([route(<<"GET">>, <<"/otp">>, [js(200, #{message_id => <<"m1">>, code => null, confidence => <<"none">>})]),
           route(<<"GET">>, <<"/messages">>, [listing([summary()])])]),
    {error, {extraction, #{message_id := <<"m1">>}}} = best_tempmail:wait_for_code(client(), ?ADDR, #{timeout => 2})
end).

api_error_test_() -> t(fun() ->
    reset([route(<<"GET">>, <<"/usage">>, [js(429, #{error => <<"Slow down.">>, request_id => <<"req_1">>},
                                              #{<<"Retry-After">> => <<"30">>})])]),
    {error, {api_error, E} = Reason} = best_tempmail:get_usage(client()),
    ?assertMatch(#{status := 429, retry_after := 30, request_id := <<"req_1">>}, E),
    ?assertMatch(<<"best-tempmail: 429: Slow down.", _/binary>>, best_tempmail:format_error(Reason)),
    reset([route(<<"GET">>, <<"/health">>, [txt(502, <<"<html>Bad Gateway</html>">>, #{<<"X-Request-ID">> => <<"edge-9">>})])]),
    {error, {api_error, E2}} = best_tempmail:get_health(client()),
    ?assertMatch(#{message := <<"<html>Bad Gateway</html>">>, request_id := <<"edge-9">>}, E2)
end).

key_test_() -> t(fun() ->
    reset([route(<<"GET">>, <<"/usage">>, [js(200, #{plan => <<"free">>})])]),
    C = client(),
    {ok, _} = best_tempmail:get_usage(C),
    {ok, _} = best_tempmail:get_usage(best_tempmail:new(#{base_url => mock() ++ "/v1"})),
    [R1, R2 | _] = requests(),
    ?assertEqual(?KEY, maps:get(<<"x-api-key">>, maps:get(<<"headers">>, R1))),
    ?assertNot(maps:is_key(<<"x-api-key">>, maps:get(<<"headers">>, R2))),
    ?assertMatch(<<"best-tempmail-erlang/", _/binary>>, maps:get(<<"user-agent">>, maps:get(<<"headers">>, R1))),
    Shown = iolist_to_binary([io_lib:format("~p ~w", [C, C]), best_tempmail:describe(C)]),
    ?assertEqual(nomatch, binary:match(Shown, ?KEY))
end).

webhook_test() ->
    Body = <<"{\"event\":\"message.received\",\"timestamp\":1766829600,\"address\":\"a@b.site\",\"message\":{\"id\":\"m1\",\"subject\":\"Hi\"}}">>,
    Sig = <<"v1,EQb7/NtzC0YwoxYyuSJqowVb4/YJYDvErWCVykNThJM=">>,
    {ok, #{<<"message">> := #{<<"subject">> := <<"Hi">>}}} =
        best_tempmail:verify_webhook(<<"whsec_test">>, <<"1766829600">>, Sig, Body, 0),
    Tampered = binary:replace(Body, <<"Hi">>, <<"Ho">>),
    {error, {invalid_signature, _}} = best_tempmail:verify_webhook(<<"whsec_test">>, <<"1766829600">>, Sig, Tampered, 0),
    {error, {invalid_signature, _}} = best_tempmail:verify_webhook(<<"whsec_test">>, <<"1766829600">>, Sig, Body),
    {error, {invalid_signature, _}} = best_tempmail:verify_webhook(<<"other">>, <<"1766829600">>, Sig, Body, 0).
