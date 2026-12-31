-module(rl_buckets_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([export_all, nowarn_export_all]).

all() ->
    [first_take_is_allowed, burst_then_denied_with_retry_after, refills_over_time,
     cost_from_body, rejects_invalid_costs, peek_spends_nothing, reset_refills,
     unknown_policy_is_404, keys_are_percent_decoded, rejects_long_keys,
     policy_change_keeps_level, policy_change_after_full_refill_is_full,
     policy_change_after_sweep_is_full, policy_change_applies_new_rate_from_the_change,
     concurrent_takes_never_overspend].

init_per_suite(Config) -> rl_test_http:start(Config).
end_per_suite(Config) -> rl_test_http:stop(Config).

%% Each case gets its own policy so buckets never leak between cases.
init_per_testcase(Case, Config) ->
    rl_clock:freeze(1798441800000),
    Name = atom_to_list(Case),
    {201, _, _} = rl_test_http:put(Config, "/v1/policies/" ++ Name,
                                   #{capacity => 10, refill_tokens => 1, refill_interval_ms => 1000}),
    [{policy, Name} | Config].

end_per_testcase(_, _Config) ->
    rl_clock:unfreeze().

bucket(Config, Key) ->
    "/v1/policies/" ++ ?config(policy, Config) ++ "/buckets/" ++ Key.

take(Config, Key) -> take(Config, Key, none).
take(Config, Key, Body) ->
    rl_test_http:request(Config, post, bucket(Config, Key) ++ "/take", [], Body).

first_take_is_allowed(Config) ->
    {200, Headers, Decision} = take(Config, "user:42"),
    ?assertEqual("application/json", rl_test_http:content_type(Headers)),
    ?assertEqual(#{<<"allowed">> => true,
                   <<"policy">> => <<"first_take_is_allowed">>,
                   <<"key">> => <<"user:42">>,
                   <<"cost">> => 1,
                   <<"limit">> => 10,
                   <<"remaining">> => 9,
                   <<"retry_after_ms">> => 0,
                   <<"reset_after_ms">> => 1000}, Decision).

burst_then_denied_with_retry_after(Config) ->
    [{200, _, _} = take(Config, "k") || _ <- lists:seq(1, 10)],
    {429, Headers, Decision} = take(Config, "k"),
    ?assertEqual("1", rl_test_http:header("retry-after", Headers)),
    ?assertMatch(#{<<"allowed">> := false, <<"remaining">> := 0,
                   <<"retry_after_ms">> := 1000, <<"reset_after_ms">> := 10000}, Decision),
    %% Retry-After rounds up to whole seconds.
    rl_clock:advance(200),
    {429, H2, #{<<"retry_after_ms">> := 800}} = take(Config, "k"),
    ?assertEqual("1", rl_test_http:header("retry-after", H2)),
    {429, H3, #{<<"retry_after_ms">> := 4800}} = take(Config, "k", #{cost => 5}),
    ?assertEqual("5", rl_test_http:header("retry-after", H3)).

refills_over_time(Config) ->
    [{200, _, _} = take(Config, "k") || _ <- lists:seq(1, 10)],
    rl_clock:advance(2500),
    %% 2.5 tokens: two takes fit, and the half token left needs 500ms more.
    {200, _, #{<<"remaining">> := 1}} = take(Config, "k"),
    {200, _, #{<<"remaining">> := 0}} = take(Config, "k"),
    {429, _, #{<<"retry_after_ms">> := 500}} = take(Config, "k").

cost_from_body(Config) ->
    {200, _, #{<<"cost">> := 4, <<"remaining">> := 6}} = take(Config, "k", #{cost => 4}),
    {429, _, #{<<"cost">> := 7, <<"remaining">> := 6}} = take(Config, "k", #{cost => 7}),
    %% An empty JSON object is the same as no body.
    {200, _, #{<<"cost">> := 1, <<"remaining">> := 5}} = take(Config, "k", #{}).

rejects_invalid_costs(Config) ->
    lists:foreach(
      fun({Body, Detail}) ->
              {422, _, Problem} = take(Config, "k", Body),
              ?assertMatch(#{<<"detail">> := Detail}, Problem)
      end,
      [{#{cost => 0}, <<"cost must be an integer from 1 to 10">>},
       {#{cost => 11}, <<"cost must be an integer from 1 to 10">>},
       {#{cost => 1.5}, <<"cost must be an integer from 1 to 10">>},
       {#{amount => 1}, <<"unknown field: amount">>}]),
    {400, _, _} = take(Config, "k", {raw, "application/json", <<"[">>}),
    %% Nothing was spent by the rejected requests.
    {200, _, #{<<"remaining">> := 10}} = rl_test_http:get(Config, bucket(Config, "k")).

peek_spends_nothing(Config) ->
    Fresh = #{<<"policy">> => <<"peek_spends_nothing">>, <<"key">> => <<"k">>,
              <<"limit">> => 10, <<"remaining">> => 10, <<"reset_after_ms">> => 0},
    ?assertEqual({200, Fresh}, status_body(rl_test_http:get(Config, bucket(Config, "k")))),
    {200, _, _} = take(Config, "k", #{cost => 3}),
    {200, _, #{<<"remaining">> := 7, <<"reset_after_ms">> := 3000}} =
        rl_test_http:get(Config, bucket(Config, "k")),
    {200, _, #{<<"remaining">> := 7}} = rl_test_http:get(Config, bucket(Config, "k")).

reset_refills(Config) ->
    {200, _, _} = take(Config, "k", #{cost => 10}),
    {204, _, <<>>} = rl_test_http:delete(Config, bucket(Config, "k")),
    {200, _, #{<<"remaining">> := 10}} = rl_test_http:get(Config, bucket(Config, "k")),
    %% Resetting a bucket that was never used is fine too.
    {204, _, <<>>} = rl_test_http:delete(Config, bucket(Config, "never-used")).

unknown_policy_is_404(Config) ->
    Path = "/v1/policies/missing/buckets/k",
    {404, _, #{<<"detail">> := <<"No policy named missing">>}} =
        rl_test_http:post(Config, Path ++ "/take", #{}),
    {404, _, _} = rl_test_http:get(Config, Path),
    {404, _, _} = rl_test_http:delete(Config, Path).

keys_are_percent_decoded(Config) ->
    {200, _, #{<<"key">> := <<"user:42">>}} = take(Config, "user%3A42"),
    {200, _, #{<<"key">> := <<"user:42">>, <<"remaining">> := 8}} = take(Config, "user:42"),
    {200, _, #{<<"key">> := <<"a/b c">>}} = take(Config, "a%2Fb%20c"),
    {200, _, #{<<"key">> := <<"caf", 16#c3, 16#a9>>}} = take(Config, "caf%C3%A9").

rejects_long_keys(Config) ->
    {200, _, _} = take(Config, lists:duplicate(256, $k)),
    {422, _, #{<<"detail">> := <<"key must be 1 to 256 bytes">>}} =
        take(Config, lists:duplicate(257, $k)).

policy_change_keeps_level(Config) ->
    {200, _, _} = take(Config, "k", #{cost => 7}),
    {200, _, _} = rl_test_http:put(Config, "/v1/policies/" ++ ?config(policy, Config),
                                   #{capacity => 20, refill_tokens => 1, refill_interval_ms => 1000}),
    {200, _, #{<<"limit">> := 20, <<"remaining">> := 3}} = rl_test_http:get(Config, bucket(Config, "k")),
    {200, _, _} = rl_test_http:put(Config, "/v1/policies/" ++ ?config(policy, Config),
                                   #{capacity => 2, refill_tokens => 1, refill_interval_ms => 1000}),
    {200, _, #{<<"limit">> := 2, <<"remaining">> := 2}} = rl_test_http:get(Config, bucket(Config, "k")).

%% 100 clients race for a bucket of 10 with the clock frozen: exactly 10 win.
concurrent_takes_never_overspend(Config) ->
    Parent = self(),
    Pids = [spawn_link(fun() ->
                               {Status, _, _} = take(Config, "hot"),
                               Parent ! {self(), Status}
                       end) || _ <- lists:seq(1, 100)],
    Statuses = [receive {Pid, S} -> S after 10000 -> timeout end || Pid <- Pids],
    ?assertEqual(10, length([S || S <- Statuses, S =:= 200])),
    ?assertEqual(90, length([S || S <- Statuses, S =:= 429])).

status_body({Status, _, Body}) -> {Status, Body}.

%% The case a review found: a bucket the sweeper removed and one it kept must
%% look the same after the policy changes. Neither is swept here; the second
%% case below covers the swept one.
policy_change_after_full_refill_is_full(Config) ->
    Path = "/v1/policies/" ++ ?config(policy, Config),
    {200, _, _} = take(Config, "k", #{cost => 10}),
    rl_clock:advance(10000),
    {200, _, _} = rl_test_http:put(Config, Path,
                                   #{capacity => 10, refill_tokens => 1, refill_interval_ms => 10000}),
    {200, _, #{<<"remaining">> := 10}} = rl_test_http:get(Config, bucket(Config, "k")).

policy_change_after_sweep_is_full(Config) ->
    Path = "/v1/policies/" ++ ?config(policy, Config),
    {200, _, _} = take(Config, "k", #{cost => 10}),
    rl_clock:advance(10000),
    _ = rl_sweeper:sweep_now(),
    {200, _, _} = rl_test_http:put(Config, Path,
                                   #{capacity => 10, refill_tokens => 1, refill_interval_ms => 10000}),
    {200, _, #{<<"remaining">> := 10}} = rl_test_http:get(Config, bucket(Config, "k")).

%% Tokens earned before a change count at the old rate; after it, the new one.
policy_change_applies_new_rate_from_the_change(Config) ->
    Path = "/v1/policies/" ++ ?config(policy, Config),
    {200, _, _} = take(Config, "k", #{cost => 10}),
    rl_clock:advance(3000),
    {200, _, _} = rl_test_http:put(Config, Path,
                                   #{capacity => 10, refill_tokens => 1, refill_interval_ms => 10000}),
    {200, _, #{<<"remaining">> := 3}} = rl_test_http:get(Config, bucket(Config, "k")),
    rl_clock:advance(10000),
    {200, _, #{<<"remaining">> := 4}} = rl_test_http:get(Config, bucket(Config, "k")).
