#!/usr/bin/env escript
%%! -pa _build/default/lib/best_tempmail/ebin
%% Checks this package against the real API. Needs BTM_API_KEY. Exits 1 on any failure.
%%   rebar3 compile && escript examples/live_check.escript
main(_) ->
    Key = os:getenv("BTM_API_KEY", ""),
    Key =:= "" andalso begin
        io:format(standard_error, "BTM_API_KEY is not set; refusing to run a live check that would test nothing.~n", []),
        halt(1)
    end,
    C = best_tempmail:new(#{api_key => Key}),
    put(fails, 0),
    Check = fun(Name, F) ->
        try F() of
            "" -> io:format("PASS  ~s~n", [Name]);
            D -> io:format("PASS  ~s  (~ts)~n", [Name, D])
        catch _:E ->
            put(fails, get(fails) + 1),
            io:format("FAIL  ~s: ~p~n", [Name, E])
        end
    end,
    Check("usage", fun() -> {ok, #{<<"plan">> := P}} = best_tempmail:get_usage(C), ["plan ", P] end),
    Check("key not printable", fun() ->
        nomatch = binary:match(iolist_to_binary([io_lib:format("~p", [C]), best_tempmail:describe(C)]), list_to_binary(Key)), "" end),
    {ok, #{<<"address">> := A}} = best_tempmail:create_inbox(C),
    Check("create inbox", fun() -> A end),
    Check("domains", fun() -> {ok, [_ | _]} = best_tempmail:get_domains(C), "" end),
    Check("every filter accepted", fun() ->
        {ok, _} = best_tempmail:list_messages(C, A, #{from => <<"a">>, to => <<"+x">>, has_code => true, order => oldest, limit => 5}), "" end),
    Check("filtered wait times out", fun() ->
        {error, {no_message, _}} = best_tempmail:wait_for_message(C, A, #{timeout => 3, filters => #{subject => <<"never">>}}), "" end),
    Check("unfiltered wait honours 60s", fun() ->
        T0 = erlang:monotonic_time(millisecond),
        {error, {no_message, _}} = best_tempmail:wait_for_message(C, A, #{timeout => 60}),
        S = (erlang:monotonic_time(millisecond) - T0) / 1000,
        true = S >= 59,
        io_lib:format("waited ~ps", [round(S)]) end),
    Check("delete", fun() -> ok = best_tempmail:delete_inbox(C, A), "" end),
    Check("delete again", fun() -> ok = best_tempmail:delete_inbox(C, A), "" end),
    case get(fails) of
        0 -> io:format("~nALL PASSED~n"), halt(0);
        N -> io:format("~n~p FAILED~n", [N]), halt(1)
    end.
