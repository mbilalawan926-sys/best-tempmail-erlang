# best-tempmail for Erlang

Disposable email inboxes for automated tests. Create a throwaway address, wait for the
email, and get the verification code or the link to click. OTP 25 or newer, nothing outside OTP.

```erlang
%% rebar.config: the Hex package is best_tempmail_erl, the application best_tempmail
{deps, [{best_tempmail, {pkg, best_tempmail_erl}}]}.
```

```erlang
C = best_tempmail:new(#{api_key => os:getenv("BTM_API_KEY", "")}),
{ok, Code} = best_tempmail:with_inbox(C, fun(#{<<"address">> := Address}) ->   % deleted afterwards
    sign_up(Address),
    {ok, C1} = best_tempmail:wait_for_code(C, Address, #{timeout => 60, filters => #{subject => <<"verify">>}}),
    C1
end).
```

Get a key at [best-tempmail.com/api](https://best-tempmail.com/api). Without one the free
tier applies.

## What the wait does right

- It looks at mail that **already arrived** before long-polling, so a fast email is never missed.
- With a filter it polls the listing instead, because the long poll cannot filter.
- The timeout is yours: it keeps waiting across as many 50-second polls as it takes.
- `wait_for_code` returns `{error, {extraction, _}}` if the mail held no code, never an empty code.

## Search

```erlang
best_tempmail:list_messages(C, Address, #{from => <<"github">>, subject => <<"verify">>, to => <<"+signup">>,
    body => <<"click">>, exclude_from => <<"newsletter">>, attachment_type => <<"pdf">>, has_code => true,
    order => oldest, limit => 50}).
```

An unknown key returns `{error, {unknown_option, Key}}`, so a typo never quietly matches everything.

## Errors

Every call returns `{ok, Value}` or `{error, Reason}`; `best_tempmail:format_error(Reason)` makes it
readable. Reasons: `{api_error, #{status, message, request_id, retry_after}}`, `{no_message, _}`,
`{extraction, #{message_id, ...}}`, `{invalid_signature, _}`, `{transport, _}`. Deleting an inbox
that is already gone returns `ok`. The key is kept inside a closure, so printing the client never
shows it.

## Webhooks

```erlang
%% Timestamp and Signature come from the delivery's headers
{ok, Event} = best_tempmail:verify_webhook(Secret, Timestamp, Signature, RawBody).
```

Pass the raw body exactly as received. It returns `{error, {invalid_signature, _}}` on a bad
signature or a timestamp more than 5 minutes off.

## Tests

```sh
python3 test/mock_server.py 8765 &
rebar3 eunit
```

MIT licensed.
