%% Policies and buckets in Mnesia disc_copies tables: reads come from
%% memory, and every write is synced to Mnesia's transaction log on disk
%% (through rl_syncer) before the caller gets an answer.
%%
%% Every operation that reads and writes a bucket runs in one transaction
%% holding a write lock on that bucket, so concurrent takes on the same key
%% are serialised and can't overspend.
-module(rl_store).

-export([start/0, bucket_count/0, idempotency_key_count/0, sweep/1]).
-export([put_policy/3, get_policy/1, list_policies/0, delete_policy/1]).
-export([take/5, peek/3, reset/2]).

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

%% The first decision made for an Idempotency-Key, kept for a day.
-record(rl_idempotency, {
    key :: binary(),
    request :: {binary(), binary(), term()},
    outcome :: allowed | denied,
    capacity :: pos_integer(),
    info :: rl_bucket:decision_info(),
    expires_ms :: integer()
}).

-define(IDEMPOTENCY_TTL_MS, 86400000).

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
    ok = ensure_table(rl_idempotency, [{attributes, record_info(fields, rl_idempotency)},
                                       {type, set}]),
    ok = mnesia:wait_for_tables([rl_policy, rl_bucket, rl_idempotency], ?TABLE_TIMEOUT).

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

%% Replacing a policy settles every bucket under it in the same transaction:
%% each keeps the tokens it had earned at the old rate, and refills at the
%% new rate from now. This costs one write per active bucket of the policy.
-spec put_policy(binary(), settings(), integer()) -> {created | replaced, policy()}.
put_policy(Name, #{capacity := C, refill_tokens := R, refill_interval_ms := I}, Now) ->
    durable_transaction(fun() ->
        {Result, CreatedAt} = case mnesia:read(rl_policy, Name, write) of
                                  [] ->
                                      {created, Now};
                                  [#rl_policy{created_at = At} = OldRec] ->
                                      ok = settle_buckets(to_map(OldRec),
                                                          #{capacity => C, refill_tokens => R,
                                                            refill_interval_ms => I}, Now),
                                      {replaced, At}
                              end,
        Rec = #rl_policy{name = Name, capacity = C, refill_tokens = R,
                         refill_interval_ms = I, created_at = CreatedAt, updated_at = Now},
        ok = mnesia:write(Rec),
        {Result, to_map(Rec)}
    end).

settle_buckets(#{name := Name} = Old, New, Now) ->
    Ids = policy_bucket_ids(Name),
    lists:foreach(
      fun(Id) ->
              case rl_bucket:settle(Old, New, read_bucket(Id, write), Now) of
                  undefined -> ok = mnesia:delete({rl_bucket, Id});
                  Settled -> ok = write_bucket(Id, Settled)
              end
      end, Ids).

policy_bucket_ids(Name) ->
    mnesia:select(rl_bucket, [{{rl_bucket, {Name, '_'}, '_', '_', '_'}, [],
                               [{element, #rl_bucket.id, '$_'}]}], write).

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
                Ids = policy_bucket_ids(Name),
                lists:foreach(fun(Id) -> ok = mnesia:delete({rl_bucket, Id}) end, Ids)
        end
    end).

%%% Buckets

%% Cost is checked here because its upper bound is the policy's capacity.
%%
%% With an idempotency key, the key is looked up in the same transaction as
%% the take, so concurrent retries with one key spend once: the first to get
%% the lock decides and stores its decision, and the rest replay it.
-spec take(binary(), binary(), term(), integer(), binary() | undefined) ->
    {allowed | denied, pos_integer(), rl_bucket:decision_info(), Replayed :: boolean()}
    | {error, not_found | {invalid_cost, pos_integer()} | idempotency_conflict}.
take(Name, Key, Cost, Now, IdemKey) ->
    Result = transaction(fun() ->
        case stored_decision(IdemKey, {Name, Key, Cost}, Now) of
            none -> decide(Name, Key, Cost, Now, IdemKey);
            Stored -> Stored
        end
    end),
    %% Only a fresh decision wrote anything: a bucket, a stored decision or
    %% both. Errors and replays wrote nothing.
    case Result of
        {_, _, _, false} -> rl_syncer:sync();
        _ -> ok
    end,
    Result.

stored_decision(undefined, _Request, _Now) ->
    none;
stored_decision(IdemKey, Request, Now) ->
    case mnesia:read(rl_idempotency, IdemKey, write) of
        [#rl_idempotency{expires_ms = Expires}] when Now >= Expires ->
            none;
        [#rl_idempotency{request = Request, outcome = Outcome, capacity = C, info = Info}] ->
            {Outcome, C, Info, true};
        [#rl_idempotency{}] ->
            {error, idempotency_conflict};
        [] ->
            none
    end.

decide(Name, Key, Cost, Now, IdemKey) ->
    case mnesia:read(rl_policy, Name) of
        [] ->
            {error, not_found};
        [#rl_policy{capacity = C}] when not is_integer(Cost); Cost < 1; Cost > C ->
            {error, {invalid_cost, C}};
        [#rl_policy{capacity = C} = Rec] ->
            Policy = to_map(Rec),
            {Outcome, Info} =
                case rl_bucket:take(Policy, read_bucket({Name, Key}, write), Cost, Now) of
                    {allowed, NewBucket, I} ->
                        ok = write_bucket({Name, Key}, NewBucket),
                        {allowed, I};
                    {denied, I} ->
                        {denied, I}
                end,
            ok = store_decision(IdemKey, {Name, Key, Cost}, Outcome, C, Info, Now),
            {Outcome, C, Info, false}
    end.

store_decision(undefined, _Request, _Outcome, _C, _Info, _Now) ->
    ok;
store_decision(IdemKey, Request, Outcome, C, Info, Now) ->
    mnesia:write(#rl_idempotency{key = IdemKey, request = Request, outcome = Outcome,
                                 capacity = C, info = Info,
                                 expires_ms = Now + ?IDEMPOTENCY_TTL_MS}).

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
%%
%% Expired idempotency keys are removed in the same pass; they are not
%% counted in the result.
-spec sweep(integer()) -> non_neg_integer().
sweep(Now) ->
    ok = sweep_idempotency_keys(Now),
    sweep(mnesia:dirty_first(rl_bucket), Now, #{}, 0).

-spec idempotency_key_count() -> non_neg_integer().
idempotency_key_count() ->
    mnesia:table_info(rl_idempotency, size).

sweep_idempotency_keys(Now) ->
    %% A tuple pattern rather than a record, whose field types don't allow '_'.
    Expired = mnesia:dirty_select(rl_idempotency,
                                  [{{rl_idempotency, '$1', '_', '_', '_', '_', '$2'},
                                    [{'=<', '$2', Now}], ['$1']}]),
    lists:foreach(fun(K) -> delete_if_expired(K, Now) end, Expired).

delete_if_expired(IdemKey, Now) ->
    transaction(fun() ->
        case mnesia:read(rl_idempotency, IdemKey, write) of
            [#rl_idempotency{expires_ms = E}] when E =< Now -> mnesia:delete({rl_idempotency, IdemKey});
            _ -> ok
        end
    end).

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
