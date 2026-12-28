%% The HTTP listener and its routes.
-module(rl_http).

-export([start/1, stop/0, port/0]).

-define(LISTENER, rl_http_listener).

-spec start(inet:port_number()) -> ok.
start(Port) ->
    Dispatch = cowboy_router:compile([{'_', routes()}]),
    {ok, _} = cowboy:start_clear(?LISTENER, [{port, Port}],
                                 #{env => #{dispatch => Dispatch}}),
    ok.

-spec stop() -> ok.
stop() ->
    case cowboy:stop_listener(?LISTENER) of
        ok -> ok;
        {error, not_found} -> ok
    end.

%% The port actually bound, which differs from the configured one when that
%% was 0.
-spec port() -> inet:port_number().
port() ->
    ranch:get_port(?LISTENER).

routes() ->
    [
        {"/healthz", rl_health_h, []},
        {"/v1/policies", rl_policies_h, []},
        {"/v1/policies/:name", rl_policy_h, []},
        {"/v1/policies/:name/buckets/:key", rl_bucket_h, []},
        {"/v1/policies/:name/buckets/:key/take", rl_take_h, []},
        {'_', rl_not_found_h, []}
    ].
