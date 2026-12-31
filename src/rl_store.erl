%% Policies and buckets in Mnesia. Every operation that reads and writes a
%% bucket runs in one transaction holding a write lock on that bucket, so
%% concurrent takes on the same key are serialised and can't overspend.
-module(rl_store).

-export([start/0]).
-export([put_policy/3, get_policy/1, list_policies/0, delete_policy/1]).
-export([take/4, peek/3, reset/2]).

-record(rl_policy, {
    name :: binary(),
    capacity :: pos_integer(),
    refill_tokens :: pos_integer(),
    refill_interval_ms :: pos_integer(),
    created_at :: integer(),
    updated_at :: integer()
}).

%% Keyed by {PolicyName, Key} in an ordered_set, so every bucket of a policy
%% sits in one contiguous key range.
-record(rl_bucket, {
    id :: {binary(), binary()},
    units :: non_neg_integer(),
    interval_ms :: pos_integer(),
    updated_ms :: integer()
}).

-type policy() :: #{name := binary(),
                    capacity := pos_integer(),
                    refill_tokens := pos_integer(),
                    refill_interval_ms := pos_integer(),
                    created_at := integer(),
                    updated_at := integer()}.
-type settings() :: #{capacity := pos_integer(),
                      refill_tokens := pos_integer(),
                      refill_interval_ms := pos_integer()}.
-export_type([policy/0, settings/0]).

-define(TABLE_TIMEOUT, 30000).

-spec start() -> ok.
start() ->
    ok = ensure_table(rl_policy, [{attributes, record_info(fields, rl_policy)},
                                  {type, set}]),
    ok = ensure_table(rl_bucket, [{attributes, record_info(fields, rl_bucket)},
                                  {type, ordered_set}]),
    ok = mnesia:wait_for_tables([rl_policy, rl_bucket], ?TABLE_TIMEOUT).

ensure_table(Name, Opts) ->
    case mnesia:create_table(Name, [{ram_copies, [node()]} | Opts]) of
        {atomic, ok} -> ok;
        {aborted, {already_exists, Name}} -> ok
    end.

%%% Policies

-spec put_policy(binary(), settings(), integer()) -> {created | replaced, policy()}.
put_policy(Name, #{capacity := C, refill_tokens := R, refill_interval_ms := I}, Now) ->
    transaction(fun() ->
        {Result, CreatedAt} = case mnesia:read(rl_policy, Name, write) of
                                  [] -> {created, Now};
                                  [#rl_policy{created_at = At}] -> {replaced, At}
                              end,
        Rec = #rl_policy{name = Name, capacity = C, refill_tokens = R,
                         refill_interval_ms = I, created_at = CreatedAt, updated_at = Now},
        ok = mnesia:write(Rec),
        {Result, to_map(Rec)}
    end).

-spec get_policy(binary()) -> {ok, policy()} | {error, not_found}.
get_policy(Name) ->
    case mnesia:dirty_read(rl_policy, Name) of
        [Rec] -> {ok, to_map(Rec)};
        [] -> {error, not_found}
    end.

-spec list_policies() -> [policy()].
list_policies() ->
    Recs = transaction(fun() -> mnesia:foldl(fun(R, Acc) -> [R | Acc] end, [], rl_policy) end),
    lists:sort(fun(#{name := A}, #{name := B}) -> A =< B end, [to_map(R) || R <- Recs]).

%% Deletes the policy and all of its buckets in one transaction.
-spec delete_policy(binary()) -> ok | {error, not_found}.
delete_policy(Name) ->
    transaction(fun() ->
        case mnesia:read(rl_policy, Name, write) of
            [] ->
                {error, not_found};
            [_] ->
                ok = mnesia:delete({rl_policy, Name}),
                Ids = mnesia:select(rl_bucket, [{{rl_bucket, {Name, '_'}, '_', '_', '_'}, [],
                                                 [{element, #rl_bucket.id, '$_'}]}], write),
                lists:foreach(fun(Id) -> ok = mnesia:delete({rl_bucket, Id}) end, Ids)
        end
    end).

%%% Buckets

%% Cost is checked here because its upper bound is the policy's capacity.
-spec take(binary(), binary(), term(), integer()) ->
    {allowed | denied, policy(), rl_bucket:decision_info()}
    | {error, not_found | {invalid_cost, pos_integer()}}.
take(Name, Key, Cost, Now) ->
    transaction(fun() ->
        case mnesia:read(rl_policy, Name) of
            [] ->
                {error, not_found};
            [#rl_policy{capacity = C}] when not is_integer(Cost); Cost < 1; Cost > C ->
                {error, {invalid_cost, C}};
            [Rec] ->
                Policy = to_map(Rec),
                Bucket = read_bucket({Name, Key}, write),
                case rl_bucket:take(Policy, Bucket, Cost, Now) of
                    {allowed, NewBucket, Info} ->
                        ok = write_bucket({Name, Key}, NewBucket),
                        {allowed, Policy, Info};
                    {denied, Info} ->
                        {denied, Policy, Info}
                end
        end
    end).

-spec peek(binary(), binary(), integer()) -> {ok, policy(), rl_bucket:info()} | {error, not_found}.
peek(Name, Key, Now) ->
    transaction(fun() ->
        case mnesia:read(rl_policy, Name) of
            [] ->
                {error, not_found};
            [Rec] ->
                Policy = to_map(Rec),
                {ok, Policy, rl_bucket:peek(Policy, read_bucket({Name, Key}, read), Now)}
        end
    end).

%% Refills a bucket by forgetting it: a missing bucket is a full one.
-spec reset(binary(), binary()) -> ok | {error, not_found}.
reset(Name, Key) ->
    transaction(fun() ->
        case mnesia:read(rl_policy, Name) of
            [] -> {error, not_found};
            [_] -> mnesia:delete({rl_bucket, {Name, Key}})
        end
    end).

%%% Internal

read_bucket(Id, Lock) ->
    case mnesia:read(rl_bucket, Id, Lock) of
        [] -> undefined;
        [#rl_bucket{units = U, interval_ms = I, updated_ms = T}] ->
            #{units => U, interval_ms => I, updated_ms => T}
    end.

write_bucket(Id, #{units := U, interval_ms := I, updated_ms := T}) ->
    mnesia:write(#rl_bucket{id = Id, units = U, interval_ms = I, updated_ms = T}).

to_map(#rl_policy{name = N, capacity = C, refill_tokens = R, refill_interval_ms = I,
                  created_at = Created, updated_at = Updated}) ->
    #{name => N, capacity => C, refill_tokens => R, refill_interval_ms => I,
      created_at => Created, updated_at => Updated}.

transaction(Fun) ->
    case mnesia:transaction(Fun) of
        {atomic, Result} -> Result;
        {aborted, Reason} -> erlang:error({mnesia_aborted, Reason})
    end.
