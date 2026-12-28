%% Removes buckets that have refilled completely, on a timer, so storage
%% grows with the number of active keys rather than every key ever seen.
-module(rl_sweeper).
-behaviour(gen_server).

-export([start_link/1, sweep_now/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-include_lib("kernel/include/logger.hrl").

-spec start_link(pos_integer()) -> gen_server:start_ret().
start_link(IntervalMs) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, IntervalMs, []).

%% Sweeps straight away and returns how many buckets were removed.
-spec sweep_now() -> non_neg_integer().
sweep_now() ->
    gen_server:call(?MODULE, sweep_now, infinity).

-spec init(pos_integer()) -> {ok, pos_integer()}.
init(IntervalMs) ->
    schedule(IntervalMs),
    {ok, IntervalMs}.

-spec handle_call(sweep_now, gen_server:from(), pos_integer()) ->
    {reply, non_neg_integer(), pos_integer()}.
handle_call(sweep_now, _From, IntervalMs) ->
    {reply, sweep(), IntervalMs}.

-spec handle_cast(term(), pos_integer()) -> {noreply, pos_integer()}.
handle_cast(_Msg, IntervalMs) ->
    {noreply, IntervalMs}.

-spec handle_info(term(), pos_integer()) -> {noreply, pos_integer()}.
handle_info(sweep, IntervalMs) ->
    _ = sweep(),
    schedule(IntervalMs),
    {noreply, IntervalMs};
handle_info(_Msg, IntervalMs) ->
    {noreply, IntervalMs}.

sweep() ->
    Start = erlang:monotonic_time(millisecond),
    Removed = rl_store:sweep(rl_clock:now_ms()),
    Removed > 0 andalso
        ?LOG_NOTICE(#{msg => swept_full_buckets, removed => Removed,
                      remaining => rl_store:bucket_count(),
                      took_ms => erlang:monotonic_time(millisecond) - Start}),
    Removed.

schedule(IntervalMs) ->
    erlang:send_after(IntervalMs, self(), sweep).
