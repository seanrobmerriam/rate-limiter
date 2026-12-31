%% Validation of names, keys and bodies. Each check returns the problem
%% detail a client sees, so the wording lives in one place.
-module(rl_validate).

-export([policy_name/1, key/1, policy/1, take/1, idempotency_key/1]).

-define(MAX_COUNT, 1000000000).
-define(MAX_INTERVAL_MS, 86400000).

-spec policy_name(binary()) -> ok | {error, binary()}.
policy_name(Name) when byte_size(Name) >= 1, byte_size(Name) =< 64 ->
    case lists:all(fun name_char/1, binary_to_list(Name)) of
        true -> ok;
        false -> name_error()
    end;
policy_name(_) ->
    name_error().

name_error() ->
    {error, <<"name must be 1 to 64 characters from A-Z a-z 0-9 . _ -">>}.

name_char(C) when C >= $a, C =< $z; C >= $A, C =< $Z; C >= $0, C =< $9 -> true;
name_char(C) -> lists:member(C, ".-_").

-spec key(binary()) -> ok | {error, binary()}.
key(Key) when byte_size(Key) >= 1, byte_size(Key) =< 256 ->
    case unicode:characters_to_binary(Key) of
        Key -> ok;
        _ -> {error, <<"key must be valid UTF-8">>}
    end;
key(_) ->
    {error, <<"key must be 1 to 256 bytes">>}.

-spec policy(map()) -> {ok, rl_store:settings()} | {error, binary()}.
policy(Body) ->
    Fields = [{<<"capacity">>, ?MAX_COUNT},
              {<<"refill_tokens">>, ?MAX_COUNT},
              {<<"refill_interval_ms">>, ?MAX_INTERVAL_MS}],
    maybe
        ok ?= no_unknown_fields(Body, [F || {F, _} <- Fields]),
        {ok, Settings} ?= collect(Body, Fields, #{}),
        {ok, Settings}
    end.

collect(_Body, [], Acc) ->
    {ok, Acc};
collect(Body, [{Field, Max} | Rest], Acc) ->
    case maps:find(Field, Body) of
        error ->
            {error, <<Field/binary, " is required">>};
        {ok, V} when is_integer(V), V >= 1, V =< Max ->
            collect(Body, Rest, Acc#{binary_to_atom(Field) => V});
        {ok, _} ->
            {error, iolist_to_binary([Field, " must be an integer from 1 to ",
                                      integer_to_binary(Max)])}
    end.

%% The cost's range depends on the policy, so it is checked by the store.
-spec take(map() | none) -> {ok, term()} | {error, binary()}.
take(none) ->
    {ok, 1};
take(Body) ->
    maybe
        ok ?= no_unknown_fields(Body, [<<"cost">>]),
        {ok, maps:get(<<"cost">>, Body, 1)}
    end.

%% Absent is fine. Present, it must be 1 to 255 visible ASCII characters or
%% spaces, which is what an HTTP header can carry safely.
-spec idempotency_key(binary() | undefined) -> {ok, binary() | undefined} | {error, binary()}.
idempotency_key(undefined) ->
    {ok, undefined};
idempotency_key(Key) when byte_size(Key) >= 1, byte_size(Key) =< 255 ->
    case lists:all(fun(C) -> C >= 16#20 andalso C =< 16#7E end, binary_to_list(Key)) of
        true -> {ok, Key};
        false -> idempotency_key_error()
    end;
idempotency_key(_) ->
    idempotency_key_error().

idempotency_key_error() ->
    {error, <<"Idempotency-Key must be 1 to 255 printable ASCII characters">>}.

no_unknown_fields(Body, Known) ->
    case lists:sort(maps:keys(Body)) -- Known of
        [] -> ok;
        [Unknown | _] -> {error, <<"unknown field: ", Unknown/binary>>}
    end.
