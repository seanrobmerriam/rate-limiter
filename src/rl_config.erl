%% Configuration. Environment variables win over the application environment,
%% so the release can be configured without editing sys.config.
-module(rl_config).

-export([port/0]).

-spec port() -> inet:port_number().
port() ->
    case os:getenv("PORT") of
        false -> application:get_env(rate_limiter, port, 8080);
        Value -> list_to_integer(Value)
    end.
