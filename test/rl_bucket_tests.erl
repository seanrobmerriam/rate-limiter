%% Example-based tests for the token bucket arithmetic. The properties in
%% rl_bucket_prop_tests cover the same module over random inputs.
-module(rl_bucket_tests).

-include_lib("eunit/include/eunit.hrl").

%% 10 tokens, one more every second.
policy() -> #{capacity => 10, refill_tokens => 1, refill_interval_ms => 1000}.

new_bucket_is_full_test() ->
    ?assertEqual(#{remaining => 10, reset_after_ms => 0},
                 rl_bucket:peek(policy(), undefined, 5000)).

take_spends_cost_test() ->
    {allowed, B, Info} = rl_bucket:take(policy(), undefined, 3, 5000),
    ?assertEqual(#{remaining => 7, retry_after_ms => 0, reset_after_ms => 3000}, Info),
    ?assertEqual(#{remaining => 7, reset_after_ms => 3000}, rl_bucket:peek(policy(), B, 5000)).

burst_then_denied_test() ->
    B = take_n(policy(), undefined, 10, 0),
    ?assertEqual({denied, #{remaining => 0, retry_after_ms => 1000, reset_after_ms => 10000}},
                 rl_bucket:take(policy(), B, 1, 0)).

refills_continuously_test() ->
    B = take_n(policy(), undefined, 10, 0),
    %% Half a token after 500ms: still not enough for one request.
    ?assertMatch({denied, #{remaining := 0, retry_after_ms := 500}},
                 rl_bucket:take(policy(), B, 1, 500)),
    ?assertMatch({allowed, _, #{remaining := 0}}, rl_bucket:take(policy(), B, 1, 1000)),
    ?assertEqual(#{remaining => 2, reset_after_ms => 7500}, rl_bucket:peek(policy(), B, 2500)).

never_exceeds_capacity_test() ->
    {allowed, B, _} = rl_bucket:take(policy(), undefined, 1, 0),
    ?assertEqual(#{remaining => 10, reset_after_ms => 0},
                 rl_bucket:peek(policy(), B, 1000000)).

denied_take_is_retryable_after_retry_after_test() ->
    B = take_n(policy(), undefined, 9, 0),
    {denied, #{retry_after_ms := Wait}} = rl_bucket:take(policy(), B, 4, 0),
    ?assertEqual(3000, Wait),
    ?assertMatch({denied, _}, rl_bucket:take(policy(), B, 4, Wait - 1)),
    ?assertMatch({allowed, _, _}, rl_bucket:take(policy(), B, 4, Wait)).

fractional_rates_are_exact_test() ->
    %% 3 tokens every 7ms: after 7ms exactly 3 tokens, after 6ms only 2.
    P = #{capacity => 3, refill_tokens => 3, refill_interval_ms => 7},
    B = take_n(P, undefined, 3, 0),
    ?assertEqual(2, maps:get(remaining, rl_bucket:peek(P, B, 6))),
    ?assertEqual(3, maps:get(remaining, rl_bucket:peek(P, B, 7))).

clock_going_backwards_adds_nothing_test() ->
    B0 = take_n(policy(), undefined, 10, 10000),
    %% The clock steps back 5s. Nothing refills, and the bucket remembers the
    %% later time so the same seconds are not counted twice.
    ?assertEqual(#{remaining => 0, reset_after_ms => 10000}, rl_bucket:peek(policy(), B0, 5000)),
    {denied, _} = rl_bucket:take(policy(), B0, 1, 5000),
    ?assertEqual(1, maps:get(remaining, rl_bucket:peek(policy(), B0, 11000))).

clock_going_backwards_after_a_take_counts_once_test() ->
    {allowed, B1, _} = rl_bucket:take(policy(), take_n(policy(), undefined, 5, 10000), 1, 5000),
    %% 4 tokens left as of t=10000; at t=12000 there should be 6, not 11.
    ?assertEqual(6, maps:get(remaining, rl_bucket:peek(policy(), B1, 12000))).

policy_growth_keeps_level_test() ->
    B = take_n(policy(), undefined, 7, 0),
    Bigger = #{capacity => 20, refill_tokens => 1, refill_interval_ms => 1000},
    ?assertEqual(3, maps:get(remaining, rl_bucket:peek(Bigger, B, 0))).

policy_shrink_clamps_to_capacity_test() ->
    Smaller = #{capacity => 4, refill_tokens => 1, refill_interval_ms => 1000},
    {allowed, B, _} = rl_bucket:take(policy(), undefined, 1, 0),
    ?assertEqual(#{remaining => 4, reset_after_ms => 0}, rl_bucket:peek(Smaller, B, 0)).

interval_change_converts_units_test() ->
    %% 3 tokens left, then the policy is restated per minute instead of per
    %% second. The bucket still holds 3 tokens.
    B = take_n(policy(), undefined, 7, 0),
    PerMinute = #{capacity => 10, refill_tokens => 60, refill_interval_ms => 60000},
    ?assertEqual(3, maps:get(remaining, rl_bucket:peek(PerMinute, B, 0))),
    ?assertEqual(4, maps:get(remaining, rl_bucket:peek(PerMinute, B, 1000))).

%% Settling a bucket at a policy change: tokens up to then count at the old
%% rate, and the new rate applies from the change onwards.
settle_counts_old_rate_until_the_change_test() ->
    B = take_n(policy(), undefined, 10, 0),
    Slow = #{capacity => 10, refill_tokens => 1, refill_interval_ms => 10000},
    %% 3 tokens at the old rate by t=3000, then 1 more in the next 10s.
    S = rl_bucket:settle(policy(), Slow, B, 3000),
    ?assertEqual(3, maps:get(remaining, rl_bucket:peek(Slow, S, 3000))),
    ?assertEqual(4, maps:get(remaining, rl_bucket:peek(Slow, S, 13000))).

settle_keeps_full_buckets_full_test() ->
    %% Empty at 0, full again at 10s under the old policy. A bucket that was
    %% full when the policy changed is full under the new one, exactly like a
    %% bucket that was swept away or never used.
    B = take_n(policy(), undefined, 10, 0),
    Slow = #{capacity => 10, refill_tokens => 1, refill_interval_ms => 10000},
    ?assertEqual(undefined, rl_bucket:settle(policy(), Slow, B, 10000)),
    Bigger = #{capacity => 20, refill_tokens => 1, refill_interval_ms => 1000},
    ?assertEqual(undefined, rl_bucket:settle(policy(), Bigger, B, 10000)).

settle_clamps_to_new_capacity_test() ->
    B = take_n(policy(), undefined, 2, 0),
    Smaller = #{capacity => 4, refill_tokens => 1, refill_interval_ms => 1000},
    S = rl_bucket:settle(policy(), Smaller, B, 0),
    ?assertEqual(#{remaining => 4, reset_after_ms => 0}, rl_bucket:peek(Smaller, S, 0)).

full_bucket_test() ->
    ?assert(rl_bucket:is_full(policy(), undefined, 0)),
    {allowed, B, _} = rl_bucket:take(policy(), undefined, 1, 0),
    ?assertNot(rl_bucket:is_full(policy(), B, 999)),
    ?assert(rl_bucket:is_full(policy(), B, 1000)).

take_n(_Policy, Bucket, 0, _Now) ->
    Bucket;
take_n(Policy, Bucket, N, Now) ->
    {allowed, B, _} = rl_bucket:take(Policy, Bucket, 1, Now),
    take_n(Policy, B, N - 1, Now).
