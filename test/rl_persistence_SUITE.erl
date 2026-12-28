-module(rl_persistence_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-compile([export_all, nowarn_export_all]).

all() ->
    [buckets_survive_a_restart, buckets_refill_while_down, schema_is_on_disk,
     buckets_survive_a_crash, sweeper_removes_full_buckets_only].

-define(T0, 1798441800000).

init_per_testcase(_, Config) ->
    rl_clock:freeze(?T0),
    rl_test_http:start(Config).

end_per_testcase(_, Config) ->
    rl_clock:unfreeze(),
    rl_test_http:stop(Config).

policy() -> #{capacity => 10, refill_tokens => 1, refill_interval_ms => 1000}.

buckets_survive_a_restart(Config0) ->
    {201, _, _} = rl_test_http:put(Config0, "/v1/policies/api", policy()),
    {200, _, _} = rl_test_http:post(Config0, "/v1/policies/api/buckets/k/take", #{cost => 7}),
    Config = rl_test_http:restart(Config0),
    {200, _, #{<<"capacity">> := 10}} = rl_test_http:get(Config, "/v1/policies/api"),
    {200, _, #{<<"remaining">> := 3}} = rl_test_http:get(Config, "/v1/policies/api/buckets/k").

buckets_refill_while_down(Config0) ->
    {201, _, _} = rl_test_http:put(Config0, "/v1/policies/api", policy()),
    {200, _, _} = rl_test_http:post(Config0, "/v1/policies/api/buckets/k/take", #{cost => 10}),
    rl_clock:advance(4000),
    Config = rl_test_http:restart(Config0),
    {200, _, #{<<"remaining">> := 4}} = rl_test_http:get(Config, "/v1/policies/api/buckets/k").

schema_is_on_disk(Config) ->
    ?assertEqual(disc_copies, mnesia:table_info(schema, storage_type)),
    ?assertEqual(disc_copies, mnesia:table_info(rl_policy, storage_type)),
    ?assertEqual(disc_copies, mnesia:table_info(rl_bucket, storage_type)),
    ?assertEqual(?config(data_dir, Config), mnesia:system_info(directory)).

%% Runs the service on a separate node, spends tokens, and halts that node
%% without any shutdown, the way kill -9 or a power cut to the VM would.
%% Every take that was answered must still be spent after it comes back.
buckets_survive_a_crash(Config) ->
    DataDir = filename:join(?config(priv_dir, Config), "crash-data"),
    {Peer1, Url1} = start_peer(DataDir),
    {201, _} = http(put, Url1 ++ "/v1/policies/api", policy()),
    [{200, _} = http(post, Url1 ++ "/v1/policies/api/buckets/k/take", #{}) || _ <- lists:seq(1, 6)],
    halt_abruptly(Peer1),
    {Peer2, Url2} = start_peer(DataDir),
    {200, #{<<"remaining">> := 4}} = http(get, Url2 ++ "/v1/policies/api/buckets/k", none),
    peer:stop(Peer2).

sweeper_removes_full_buckets_only(Config) ->
    {201, _, _} = rl_test_http:put(Config, "/v1/policies/api", policy()),
    {200, _, _} = rl_test_http:post(Config, "/v1/policies/api/buckets/busy/take", #{cost => 10}),
    {200, _, _} = rl_test_http:post(Config, "/v1/policies/api/buckets/idle/take", #{cost => 1}),
    ?assertEqual(2, rl_store:bucket_count()),
    %% After 1s the idle bucket is full again and the busy one isn't.
    rl_clock:advance(1000),
    ?assertEqual(1, rl_sweeper:sweep_now()),
    ?assertEqual(1, rl_store:bucket_count()),
    {200, _, #{<<"remaining">> := 10}} = rl_test_http:get(Config, "/v1/policies/api/buckets/idle"),
    {200, _, #{<<"remaining">> := 1}} = rl_test_http:get(Config, "/v1/policies/api/buckets/busy"),
    rl_clock:advance(9000),
    ?assertEqual(1, rl_sweeper:sweep_now()),
    ?assertEqual(0, rl_store:bucket_count()).

%%% Helpers

%% The peer talks to this node over its standard I/O, so this node needs no
%% distribution. Both peers take the same node name, because a Mnesia schema
%% on disk belongs to the node that wrote it.
start_peer(DataDir) ->
    {ok, Peer, _Node} = peer:start(#{name => rl_crash_peer, connection => standard_io,
                              args => ["-pa" | code:get_path()]}),
    Call = fun(M, F, A) -> peer:call(Peer, M, F, A) end,
    _ = Call(application, load, [mnesia]),
    ok = Call(application, set_env, [mnesia, dir, DataDir]),
    ok = Call(application, load, [rate_limiter]),
    ok = Call(application, set_env, [rate_limiter, port, 0]),
    ok = Call(rl_clock, freeze, [?T0]),
    {ok, _} = Call(application, ensure_all_started, [rate_limiter]),
    Port = Call(rl_http, port, []),
    {Peer, "http://127.0.0.1:" ++ integer_to_list(Port)}.

halt_abruptly(Peer) ->
    Ref = erlang:monitor(process, Peer),
    peer:cast(Peer, erlang, halt, [137, [{flush, false}]]),
    receive {'DOWN', Ref, process, Peer, _} -> ok after 10000 -> ct:fail(peer_did_not_halt) end.

http(Method, Url, Body) ->
    Req = case Body of
        none -> {Url, []};
        _ -> {Url, [], "application/json", iolist_to_binary(json:encode(Body))}
    end,
    {ok, {{_, Status, _}, _, RespBody}} = httpc:request(Method, Req, [], [{body_format, binary}]),
    {Status, case RespBody of <<>> -> <<>>; _ -> json:decode(RespBody) end}.
