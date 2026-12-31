-module(rl_idempotency_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([export_all, nowarn_export_all]).

all() ->
    [replay_returns_stored_decision, denied_decision_replays_as_429,
     different_request_same_key_is_conflict, keys_expire_after_a_day,
     rejects_invalid_keys, errors_are_not_stored, concurrent_retries_spend_once,
     keys_survive_a_restart].

-define(T0, 1798441800000).
-define(DAY_MS, 86400000).

init_per_testcase(_, Config0) ->
    rl_clock:freeze(?T0),
    Config = rl_test_http:start(Config0),
    {201, _, _} = rl_test_http:put(Config, "/v1/policies/api",
                                   #{capacity => 10, refill_tokens => 1, refill_interval_ms => 1000}),
    Config.

end_per_testcase(_, Config) ->
    rl_clock:unfreeze(),
    rl_test_http:stop(Config).

take(Config, IdemKey, Body) ->
    rl_test_http:post(Config, "/v1/policies/api/buckets/k/take",
                      [{"idempotency-key", IdemKey}], Body).

remaining(Config) ->
    {200, _, #{<<"remaining">> := R}} = rl_test_http:get(Config, "/v1/policies/api/buckets/k"),
    R.

replay_returns_stored_decision(Config) ->
    {200, H1, First} = take(Config, "order-42", #{cost => 3}),
    ?assertEqual(undefined, rl_test_http:header("idempotent-replayed", H1)),
    rl_clock:advance(1000),
    {200, H2, Again} = take(Config, "order-42", #{cost => 3}),
    ?assertEqual("true", rl_test_http:header("idempotent-replayed", H2)),
    ?assertEqual(First, Again),
    %% Spent once: 7 left, plus one second of refill.
    ?assertEqual(8, remaining(Config)).

denied_decision_replays_as_429(Config) ->
    {200, _, _} = take(Config, "drain", #{cost => 10}),
    {429, _, Denied} = take(Config, "too-much", #{cost => 5}),
    %% Even once tokens are back, the same key gets the same answer.
    rl_clock:advance(10000),
    {429, H, Again} = take(Config, "too-much", #{cost => 5}),
    ?assertEqual(Denied, Again),
    ?assertEqual("5", rl_test_http:header("retry-after", H)),
    ?assertEqual("true", rl_test_http:header("idempotent-replayed", H)).

different_request_same_key_is_conflict(Config) ->
    {200, _, _} = take(Config, "k1", #{cost => 1}),
    {409, _, Problem} = take(Config, "k1", #{cost => 2}),
    ?assertMatch(#{<<"title">> := <<"Conflict">>,
                   <<"detail">> := <<"Idempotency-Key k1 was used for a different request">>}, Problem),
    {409, _, _} = rl_test_http:post(Config, "/v1/policies/api/buckets/other/take",
                                    [{"idempotency-key", "k1"}], #{cost => 1}),
    %% No body and {"cost": 1} are the same request.
    {200, H, _} = take(Config, "k1", none),
    ?assertEqual("true", rl_test_http:header("idempotent-replayed", H)),
    ?assertEqual(9, remaining(Config)).

keys_expire_after_a_day(Config) ->
    {200, _, _} = take(Config, "daily", #{}),
    rl_clock:advance(?DAY_MS - 1),
    {200, H1, _} = take(Config, "daily", #{}),
    ?assertEqual("true", rl_test_http:header("idempotent-replayed", H1)),
    rl_clock:advance(1),
    {200, H2, _} = take(Config, "daily", #{cost => 2}),
    ?assertEqual(undefined, rl_test_http:header("idempotent-replayed", H2)),
    %% A day after that, the new one has expired too and the sweeper drops it.
    rl_clock:advance(?DAY_MS),
    _ = rl_sweeper:sweep_now(),
    ?assertEqual(0, rl_store:idempotency_key_count()).

rejects_invalid_keys(Config) ->
    {422, _, #{<<"detail">> := Detail}} = take(Config, lists:duplicate(256, $x), #{}),
    ?assertEqual(<<"Idempotency-Key must be 1 to 255 printable ASCII characters">>, Detail),
    {200, _, _} = take(Config, lists:duplicate(255, $x), #{}).

errors_are_not_stored(Config) ->
    {422, _, _} = take(Config, "oops", #{cost => 99}),
    {404, _, _} = rl_test_http:post(Config, "/v1/policies/nope/buckets/k/take",
                                    [{"idempotency-key", "oops"}], #{}),
    {200, H, _} = take(Config, "oops", #{cost => 1}),
    ?assertEqual(undefined, rl_test_http:header("idempotent-replayed", H)).

%% A client that times out and retries hard: one spend, many replays.
concurrent_retries_spend_once(Config) ->
    Parent = self(),
    Pids = [spawn_link(fun() ->
                               {Status, H, _} = take(Config, "retry-storm", #{cost => 1}),
                               Parent ! {self(), Status, rl_test_http:header("idempotent-replayed", H)}
                       end) || _ <- lists:seq(1, 20)],
    Results = [receive {Pid, S, R} -> {S, R} after 10000 -> timeout end || Pid <- Pids],
    ?assertEqual(20, length([ok || {200, _} <- Results])),
    ?assertEqual(1, length([ok || {200, undefined} <- Results])),
    ?assertEqual(9, remaining(Config)).

keys_survive_a_restart(Config0) ->
    {200, _, First} = take(Config0, "durable", #{cost => 4}),
    Config = rl_test_http:restart(Config0),
    {200, H, Again} = take(Config, "durable", #{cost => 4}),
    ?assertEqual("true", rl_test_http:header("idempotent-replayed", H)),
    ?assertEqual(First, Again),
    ?assertEqual(6, remaining(Config)).
