%% Configuration. Environment variables win over the application environment,
%% so the release can be configured without editing sys.config.
-module(rl_config).

-export([port/0, sweep_interval_ms/0]).

-spec port() -> inet:port_number().
port() ->
    integer("PORT", port, 8080).

%% How often full buckets are swept away.
-spec sweep_interval_ms() -> pos_integer().
sweep_interval_ms() ->
    integer("SWEEP_INTERVAL_MS", sweep_interval_ms, 60000).

integer(EnvVar, Key, Default) ->
    case os:getenv(EnvVar) of
        false -> application:get_env(rate_limiter, Key, Default);
        Value -> list_to_integer(Value)
    end.
