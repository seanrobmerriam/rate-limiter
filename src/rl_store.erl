%% Policies and buckets in Mnesia disc_copies tables: reads come from
%% memory, and every write is synced to Mnesia's transaction log on disk
%% (through rl_syncer) before the caller gets an answer.
%%
%% Every operation that reads and writes a bucket runs in one transaction
%% holding a write lock on that bucket, so concurrent takes on the same key
%% are serialised and can't overspend.
-module(rl_store).

-export([start/0, bucket_count/0, sweep/1]).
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
    ok = ensure_disc_schema(),
    ok = ensure_table(rl_policy, [{attributes, record_info(fields, rl_policy)},
                                  {type, set}]),
    ok = ensure_table(rl_bucket, [{attributes, record_info(fields, rl_bucket)},
                                  {type, ordered_set}]),
    ok = mnesia:wait_for_tables([rl_policy, rl_bucket], ?TABLE_TIMEOUT).

%% On first boot Mnesia starts with a schema held only in memory. Converting
%% it to disc_copies writes it to the data directory, and every later boot
%% finds it there and loads the tables from disk.
ensure_disc_schema() ->
    case mnesia:table_info(schema, storage_type) of
        disc_copies -> ok;
        ram_copies -> converted(mnesia:change_table_copy_type(schema, node(), disc_copies))
    end.

ensure_table(Name, Opts) ->
    case mnesia:create_table(Name, [{disc_copies, [node()]} | Opts]) of
        {atomic, ok} ->
            ok;
        {aborted, {already_exists, Name}} ->
            ok = mnesia:wait_for_tables([Name], ?TABLE_TIMEOUT),
            case mnesia:table_info(Name, storage_type) of
                disc_copies -> ok;
                _ -> converted(mnesia:change_table_copy_type(Name, node(), disc_copies))
            end
    end.

converted({atomic, ok}) -> ok;
converted({aborted, Reason}) -> erlang:error({mnesia_aborted, Reason}).

%%% Policies

-spec put_policy(binary(), settings(), integer()) -> {created | replaced, policy()}.
put_policy(Name, #{capacity := C, refill_tokens := R, refill_interval_ms := I}, Now) ->
    durable_transaction(fun() ->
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
    durable_transaction(fun() ->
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
    Result = transaction(fun() ->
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
    end),
    %% Only an allowed take wrote anything.
    case Result of
        {allowed, _, _} -> rl_syncer:sync();
        _ -> ok
    end,
    Result.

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
    durable_transaction(fun() ->
        case mnesia:read(rl_policy, Name) of
            [] -> {error, not_found};
            [_] -> mnesia:delete({rl_bucket, {Name, Key}})
        end
    end).

%%% Housekeeping

-spec bucket_count() -> non_neg_integer().
bucket_count() ->
    mnesia:table_info(rl_bucket, size).

%% Deletes buckets that have refilled completely by Now. A full bucket and a
%% missing one behave the same, so this only frees space. Candidates are
%% found with dirty reads and each one is checked again under a lock before
%% it is deleted, in case a take reached it in between.
-spec sweep(integer()) -> non_neg_integer().
sweep(Now) ->
    sweep(mnesia:dirty_first(rl_bucket), Now, #{}, 0).

sweep('$end_of_table', _Now, _Policies, Count) ->
    Count;
sweep({Name, _} = Id, Now, Policies0, Count) ->
    Next = mnesia:dirty_next(rl_bucket, Id),
    {Policy, Policies} = cached_policy(Name, Policies0),
    Full = Policy =/= undefined andalso
        rl_bucket:is_full(Policy, dirty_bucket(Id), Now),
    case Full andalso delete_if_full(Id, Now) of
        true -> sweep(Next, Now, Policies, Count + 1);
        false -> sweep(Next, Now, Policies, Count)
    end.

cached_policy(Name, Cache) ->
    case Cache of
        #{Name := P} -> {P, Cache};
        _ ->
            P = case get_policy(Name) of
                    {ok, Found} -> Found;
                    {error, not_found} -> undefined
                end,
            {P, Cache#{Name => P}}
    end.

dirty_bucket(Id) ->
    case mnesia:dirty_read(rl_bucket, Id) of
        [] -> undefined;
        [#rl_bucket{units = U, interval_ms = I, updated_ms = T}] ->
            #{units => U, interval_ms => I, updated_ms => T}
    end.

delete_if_full({Name, _} = Id, Now) ->
    transaction(fun() ->
        case mnesia:read(rl_policy, Name) of
            [] ->
                false;
            [Rec] ->
                case read_bucket(Id, write) of
                    undefined ->
                        false;
                    Bucket ->
                        rl_bucket:is_full(to_map(Rec), Bucket, Now)
                            andalso mnesia:delete({rl_bucket, Id}) =:= ok
                end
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

%% sync_transaction hands the commit record to the log before returning,
%% rather than queueing it, so the rl_syncer:sync/0 that follows a write is
%% sure to cover it.
transaction(Fun) ->
    case mnesia:sync_transaction(Fun) of
        {atomic, Result} -> Result;
        {aborted, Reason} -> erlang:error({mnesia_aborted, Reason})
    end.

durable_transaction(Fun) ->
    Result = transaction(Fun),
    ok = rl_syncer:sync(),
    Result.
