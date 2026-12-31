-module(rate_limiter_app).
-behaviour(application).

-export([start/2, prep_stop/1, stop/1]).

-spec start(application:start_type(), term()) -> {ok, pid()} | {error, term()}.
start(_Type, _Args) ->
    ok = rl_store:start(),
    case rate_limiter_sup:start_link() of
        {ok, Pid} ->
            ok = rl_http:start(rl_config:port()),
            {ok, Pid};
        Error ->
            Error
    end.

%% Stop taking requests before the supervision tree goes away.
-spec prep_stop(term()) -> term().
prep_stop(State) ->
    ok = rl_http:stop(),
    State.

-spec stop(term()) -> ok.
stop(_State) ->
    ok.
