%% Token bucket arithmetic. Pure functions of a policy, a stored bucket and
%% the current time, so every rule here is tested without a clock or a store.
%%
%% Tokens are counted in integer units of one token x refill_interval_ms.
%% In those units the bucket gains exactly refill_tokens per millisecond,
%% holds at most capacity x refill_interval_ms, and a take of N tokens costs
%% N x refill_interval_ms. Nothing is ever rounded until it is reported.
-module(rl_bucket).

-export([level/3, peek/3, take/4, is_full/3, settle/4]).

-type policy() :: #{capacity := pos_integer(),
                    refill_tokens := pos_integer(),
                    refill_interval_ms := pos_integer(),
                    atom() => term()}.

%% A stored bucket. `undefined` is a bucket that has never been used, which
%% is the same as a full one. `interval_ms` records the refill interval the
%% units were counted in, so a policy change can convert them.
-type bucket() :: #{units := non_neg_integer(),
                    interval_ms := pos_integer(),
                    updated_ms := integer()}
                | undefined.

-type info() :: #{remaining := non_neg_integer(),
                  reset_after_ms := non_neg_integer()}.
-type decision_info() :: #{remaining := non_neg_integer(),
                           retry_after_ms := non_neg_integer(),
                           reset_after_ms := non_neg_integer()}.

-export_type([policy/0, bucket/0, info/0, decision_info/0]).

%% The bucket's level in units at time Now, after refilling and after
%% converting to the policy's current interval.
-spec level(policy(), bucket(), integer()) -> non_neg_integer().
level(#{capacity := C, refill_interval_ms := I}, undefined, _Now) ->
    C * I;
level(#{capacity := C, refill_tokens := R, refill_interval_ms := I},
      #{units := U0, interval_ms := I0, updated_ms := T0}, Now) ->
    %% Rounds down when the interval changed, so a policy change never adds.
    U1 = U0 * I div I0,
    Elapsed = max(0, Now - T0),
    min(C * I, U1 + Elapsed * R).

-spec peek(policy(), bucket(), integer()) -> info().
peek(Policy, Bucket, Now) ->
    describe(Policy, level(Policy, Bucket, Now)).

%% Spends Cost tokens if the bucket holds that many. A denied take changes
%% nothing, so there is nothing to store.
-spec take(policy(), bucket(), pos_integer(), integer()) ->
    {allowed, bucket(), decision_info()} | {denied, decision_info()}.
take(#{refill_tokens := R, refill_interval_ms := I} = Policy, Bucket, Cost, Now) ->
    Level = level(Policy, Bucket, Now),
    Price = Cost * I,
    case Level >= Price of
        true ->
            Left = Level - Price,
            Stored = #{units => Left,
                       interval_ms => I,
                       updated_ms => stored_time(Bucket, Now)},
            {allowed, Stored, (describe(Policy, Left))#{retry_after_ms => 0}};
        false ->
            Wait = ceil_div(Price - Level, R),
            {denied, (describe(Policy, Level))#{retry_after_ms => Wait}}
    end.

-spec is_full(policy(), bucket(), integer()) -> boolean().
is_full(#{capacity := C, refill_interval_ms := I} = Policy, Bucket, Now) ->
    level(Policy, Bucket, Now) =:= C * I.

%% Rewrites a bucket for a new policy at the moment the policy changes.
%% Tokens earned up to Now count at the old rate; from Now on the new rate
%% applies. A bucket that is full at Now is full under the new policy too, so
%% it is dropped, the same as one the sweeper removed or one never used.
-spec settle(policy(), policy(), bucket(), integer()) -> bucket().
settle(_Old, _New, undefined, _Now) ->
    undefined;
settle(#{refill_interval_ms := I1} = Old, #{capacity := C2, refill_interval_ms := I2},
       Bucket, Now) ->
    case is_full(Old, Bucket, Now) of
        true ->
            undefined;
        false ->
            Units = min(C2 * I2, level(Old, Bucket, Now) * I2 div I1),
            #{units => Units, interval_ms => I2, updated_ms => stored_time(Bucket, Now)}
    end.

%%% Internal

describe(#{capacity := C, refill_tokens := R, refill_interval_ms := I}, Level) ->
    #{remaining => Level div I,
      reset_after_ms => ceil_div(C * I - Level, R)}.

%% If the clock has stepped back since the last write, keep the later time:
%% the level already includes the refill up to then, and storing the earlier
%% time would count those milliseconds a second time.
stored_time(undefined, Now) -> Now;
stored_time(#{updated_ms := T0}, Now) -> max(T0, Now).

ceil_div(0, _) -> 0;
ceil_div(N, D) -> (N + D - 1) div D.
