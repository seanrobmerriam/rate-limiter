-module(rl_policies_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([export_all, nowarn_export_all]).

all() ->
    [put_creates_then_replaces, get_one_and_missing, list_is_sorted,
     rejects_invalid_bodies, rejects_invalid_names, rejects_bad_json,
     rejects_wrong_content_type, delete_removes_policy_and_buckets,
     unsupported_method].

init_per_suite(Config) -> rl_test_http:start(Config).
end_per_suite(Config) -> rl_test_http:stop(Config).

init_per_testcase(_, Config) ->
    rl_clock:freeze(1798441800123),   %% 2026-12-28T07:10:00.123Z
    Config.

end_per_testcase(_, _Config) ->
    rl_clock:unfreeze().

policy(Cap) ->
    #{capacity => Cap, refill_tokens => 1, refill_interval_ms => 1000}.

put_creates_then_replaces(Config) ->
    {201, _, Created} = rl_test_http:put(Config, "/v1/policies/api", policy(10)),
    ?assertEqual(#{<<"name">> => <<"api">>,
                   <<"capacity">> => 10,
                   <<"refill_tokens">> => 1,
                   <<"refill_interval_ms">> => 1000,
                   <<"created_at">> => <<"2026-12-28T07:10:00.123Z">>,
                   <<"updated_at">> => <<"2026-12-28T07:10:00.123Z">>}, Created),
    rl_clock:advance(5000),
    {200, _, Replaced} = rl_test_http:put(Config, "/v1/policies/api", policy(20)),
    ?assertMatch(#{<<"capacity">> := 20,
                   <<"created_at">> := <<"2026-12-28T07:10:00.123Z">>,
                   <<"updated_at">> := <<"2026-12-28T07:10:05.123Z">>}, Replaced).

get_one_and_missing(Config) ->
    {201, _, Created} = rl_test_http:put(Config, "/v1/policies/get-me", policy(3)),
    ?assertEqual({200, Created}, status_body(rl_test_http:get(Config, "/v1/policies/get-me"))),
    {404, Headers, Problem} = rl_test_http:get(Config, "/v1/policies/nobody"),
    ?assertEqual("application/problem+json", rl_test_http:content_type(Headers)),
    ?assertMatch(#{<<"status">> := 404,
                   <<"detail">> := <<"No policy named nobody">>}, Problem).

list_is_sorted(Config) ->
    [{_, _, _} = rl_test_http:put(Config, "/v1/policies/" ++ N, policy(1)) || N <- ["zeta", "alpha", "mid"]],
    {200, _, #{<<"policies">> := Policies}} = rl_test_http:get(Config, "/v1/policies"),
    Names = [N || #{<<"name">> := N} <- Policies],
    ?assertEqual(lists:sort(Names), Names),
    ?assert(lists:all(fun(N) -> lists:member(N, Names) end, [<<"zeta">>, <<"alpha">>, <<"mid">>])).

rejects_invalid_bodies(Config) ->
    Cases = [
        {#{refill_tokens => 1, refill_interval_ms => 1000}, <<"capacity is required">>},
        {#{capacity => 0, refill_tokens => 1, refill_interval_ms => 1000},
         <<"capacity must be an integer from 1 to 1000000000">>},
        {#{capacity => 10.0, refill_tokens => 1, refill_interval_ms => 1000},
         <<"capacity must be an integer from 1 to 1000000000">>},
        {#{capacity => <<"10">>, refill_tokens => 1, refill_interval_ms => 1000},
         <<"capacity must be an integer from 1 to 1000000000">>},
        {#{capacity => 10, refill_tokens => 1000000001, refill_interval_ms => 1000},
         <<"refill_tokens must be an integer from 1 to 1000000000">>},
        {#{capacity => 10, refill_tokens => 1, refill_interval_ms => 86400001},
         <<"refill_interval_ms must be an integer from 1 to 86400000">>},
        {#{capacity => 10, refill_tokens => 1, refill_interval_ms => 1000, burst => 5},
         <<"unknown field: burst">>}
    ],
    lists:foreach(
      fun({Body, Detail}) ->
              {422, _, Problem} = rl_test_http:put(Config, "/v1/policies/bad", Body),
              ?assertMatch(#{<<"title">> := <<"Validation failed">>, <<"detail">> := Detail}, Problem)
      end, Cases),
    ?assertMatch({404, _, _}, rl_test_http:get(Config, "/v1/policies/bad")).

rejects_invalid_names(Config) ->
    LongName = lists:duplicate(65, $a),
    lists:foreach(
      fun(Name) ->
              {422, _, Problem} = rl_test_http:put(Config, "/v1/policies/" ++ Name, policy(1)),
              ?assertMatch(#{<<"detail">> := <<"name must be 1 to 64 characters from A-Z a-z 0-9 . _ -">>}, Problem)
      end, [LongName, "has%20space", "colon:name"]).

rejects_bad_json(Config) ->
    {400, _, P1} = rl_test_http:request(Config, put, "/v1/policies/x", [],
                                        {raw, "application/json", <<"{not json">>}),
    ?assertMatch(#{<<"title">> := <<"Bad request">>, <<"detail">> := <<"Body is not valid JSON">>}, P1),
    {400, _, P2} = rl_test_http:put(Config, "/v1/policies/x", [1, 2, 3]),
    ?assertMatch(#{<<"detail">> := <<"Body must be a JSON object">>}, P2),
    {400, _, _} = rl_test_http:request(Config, put, "/v1/policies/x", [],
                                       {raw, "application/json", <<>>}).

rejects_wrong_content_type(Config) ->
    {415, _, Problem} = rl_test_http:request(Config, put, "/v1/policies/x", [],
                                             {raw, "text/plain", <<"capacity=1">>}),
    ?assertMatch(#{<<"status">> := 415}, Problem).

delete_removes_policy_and_buckets(Config) ->
    {201, _, _} = rl_test_http:put(Config, "/v1/policies/gone", policy(2)),
    {200, _, _} = rl_test_http:post(Config, "/v1/policies/gone/buckets/k/take", #{cost => 2}),
    {204, _, <<>>} = rl_test_http:delete(Config, "/v1/policies/gone"),
    {404, _, _} = rl_test_http:get(Config, "/v1/policies/gone"),
    {404, _, _} = rl_test_http:delete(Config, "/v1/policies/gone"),
    %% Recreated, the bucket starts full again.
    {201, _, _} = rl_test_http:put(Config, "/v1/policies/gone", policy(2)),
    {200, _, #{<<"remaining">> := 2}} = rl_test_http:get(Config, "/v1/policies/gone/buckets/k").

unsupported_method(Config) ->
    {405, Headers, Problem} = rl_test_http:post(Config, "/v1/policies/api", policy(1)),
    ?assertEqual("GET, PUT, DELETE", rl_test_http:header("allow", Headers)),
    ?assertMatch(#{<<"status">> := 405}, Problem).

status_body({Status, _, Body}) -> {Status, Body}.
