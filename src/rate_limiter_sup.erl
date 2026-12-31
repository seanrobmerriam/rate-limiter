-module(rate_limiter_sup).
-behaviour(supervisor).

-export([start_link/0, init/1]).

-spec start_link() -> supervisor:startlink_ret().
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

-spec init([]) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init([]) ->
    Syncer = #{id => rl_syncer, start => {rl_syncer, start_link, []}},
    Sweeper = #{id => rl_sweeper,
                start => {rl_sweeper, start_link, [rl_config:sweep_interval_ms()]}},
    {ok, {#{strategy => one_for_one, intensity => 5, period => 10}, [Syncer, Sweeper]}}.
