%% Wall-clock milliseconds. Buckets refill from wall-clock time so that they
%% keep refilling while the service is down; monotonic time would restart
%% from an arbitrary point on every boot.
%%
%% Tests freeze and step the clock instead of sleeping. The override lives in
%% a persistent term, which costs nothing to read when it is unset.
-module(rl_clock).

-export([now_ms/0, freeze/1, advance/1, unfreeze/0]).

-define(KEY, {?MODULE, frozen}).

-spec now_ms() -> integer().
now_ms() ->
    case persistent_term:get(?KEY, undefined) of
        undefined -> erlang:system_time(millisecond);
        Frozen -> Frozen
    end.

%% For tests: stop the clock at T milliseconds since the epoch.
-spec freeze(integer()) -> ok.
freeze(T) ->
    persistent_term:put(?KEY, T).

%% For tests: move a frozen clock forward (or back, with a negative step).
-spec advance(integer()) -> ok.
advance(Ms) ->
    freeze(now_ms() + Ms).

-spec unfreeze() -> ok.
unfreeze() ->
    _ = persistent_term:erase(?KEY),
    ok.
