%% Group commit for Mnesia's transaction log.
%%
%% A committed Mnesia transaction is handed to disk_log, which buffers it in
%% memory for a moment before writing. If the VM dies in that moment, the
%% write is gone even though the caller was told it succeeded. Calling
%% mnesia:sync_log/0 flushes the buffer and fsyncs the file, but one fsync per
%% request would cap throughput at the disk's fsync rate.
%%
%% So callers queue here after writing. One sync runs at a time, and when it
%% finishes it answers everyone who was waiting before it started. Requests
%% that arrive during a sync share the next one. Under load, one fsync covers
%% many requests.
-module(rl_syncer).
-behaviour(gen_server).

-export([start_link/0, sync/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-type state() :: #{in_flight := [gen_server:from()] | none,
                   waiting := [gen_server:from()]}.

-spec start_link() -> gen_server:start_ret().
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Returns once everything this process wrote before calling is on disk.
-spec sync() -> ok.
sync() ->
    ok = gen_server:call(?MODULE, sync, infinity).

-spec init([]) -> {ok, state()}.
init([]) ->
    {ok, #{in_flight => none, waiting => []}}.

-spec handle_call(sync, gen_server:from(), state()) -> {noreply, state()}.
handle_call(sync, From, #{waiting := Waiting} = State) ->
    {noreply, maybe_start(State#{waiting := [From | Waiting]})}.

-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast(_Msg, State) ->
    {noreply, State}.

-spec handle_info(term(), state()) -> {noreply, state()}.
handle_info({synced, Result}, #{in_flight := Callers} = State) ->
    lists:foreach(fun(From) -> gen_server:reply(From, Result) end, Callers),
    {noreply, maybe_start(State#{in_flight := none})};
handle_info(_Msg, State) ->
    {noreply, State}.

%% The sync runs in a linked process so this server keeps queueing callers
%% while the disk works.
maybe_start(#{in_flight := none, waiting := [_ | _] = Waiting} = State) ->
    Self = self(),
    _ = spawn_link(fun() -> Self ! {synced, mnesia:sync_log()} end),
    State#{in_flight := Waiting, waiting := []};
maybe_start(State) ->
    State.
