-module(rl_health_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([healthz_reports_ok/1, unknown_path_is_a_problem/1]).

all() -> [healthz_reports_ok, unknown_path_is_a_problem].

init_per_suite(Config) -> rl_test_http:start(Config).

end_per_suite(Config) -> rl_test_http:stop(Config).

healthz_reports_ok(Config) ->
    {200, Headers, Body} = rl_test_http:get(Config, "/healthz"),
    ?assertEqual("application/json", rl_test_http:content_type(Headers)),
    ?assertEqual(#{<<"status">> => <<"ok">>}, Body).

unknown_path_is_a_problem(Config) ->
    {404, Headers, Body} = rl_test_http:get(Config, "/nope"),
    ?assertEqual("application/problem+json", rl_test_http:content_type(Headers)),
    ?assertMatch(#{<<"status">> := 404, <<"title">> := <<"Not found">>}, Body).
