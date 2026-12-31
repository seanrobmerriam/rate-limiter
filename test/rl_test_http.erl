%% Helpers for suites that talk to the running service over real HTTP.
-module(rl_test_http).

-export([start/1, stop/1, restart/1]).
-export([get/2, delete/2, put/3, post/3, post/4, request/5]).
-export([content_type/1, header/2]).

%% Starts the application on a free port with a fresh data directory.
start(Config) ->
    DataDir = filename:join(proplists:get_value(priv_dir, Config),
                            "data-" ++ integer_to_list(erlang:unique_integer([positive]))),
    %% Load first: loading an application resets its environment from the
    %% .app file, which would undo settings made before it.
    _ = application:load(mnesia),
    _ = application:load(rate_limiter),
    ok = application:set_env(mnesia, dir, DataDir),
    ok = application:set_env(rate_limiter, port, 0),
    {ok, _} = application:ensure_all_started([inets, rate_limiter]),
    [{base_url, base_url()}, {data_dir, DataDir} | Config].

stop(Config) ->
    ok = application:stop(rate_limiter),
    _ = application:stop(mnesia),
    Config.

%% Stops and starts the application with the same data directory, the way a
%% deploy or a crash would.
restart(Config) ->
    ok = application:stop(rate_limiter),
    stopped = mnesia:stop(),
    {ok, _} = application:ensure_all_started(rate_limiter),
    lists:keystore(base_url, 1, Config, {base_url, base_url()}).

base_url() ->
    "http://127.0.0.1:" ++ integer_to_list(rl_http:port()).

get(Config, Path) -> request(Config, get, Path, [], none).
delete(Config, Path) -> request(Config, delete, Path, [], none).
put(Config, Path, Body) -> request(Config, put, Path, [], Body).
post(Config, Path, Body) -> request(Config, post, Path, [], Body).
post(Config, Path, Headers, Body) -> request(Config, post, Path, Headers, Body).

%% Body is a term to encode as JSON, {raw, ContentType, Binary}, or none.
request(Config, Method, Path, Headers, Body) ->
    Url = proplists:get_value(base_url, Config) ++ Path,
    Req = case Body of
        %% httpc wants a body for POST and PUT, so "no body" is an empty one.
        none when Method =:= post; Method =:= put -> {Url, Headers, "application/json", <<>>};
        none -> {Url, Headers};
        {raw, Type, Bin} -> {Url, Headers, Type, Bin};
        Term -> {Url, Headers, "application/json", iolist_to_binary(json:encode(Term))}
    end,
    {ok, {{_, Status, _}, RespHeaders, RespBody}} =
        httpc:request(Method, Req, [{autoredirect, false}], [{body_format, binary}]),
    {Status, RespHeaders, decode(RespBody)}.

decode(<<>>) -> <<>>;
decode(Bin) -> json:decode(Bin).

content_type(Headers) ->
    case header("content-type", Headers) of
        undefined -> undefined;
        Value -> hd(string:split(Value, ";"))
    end.

header(Name, Headers) ->
    proplists:get_value(Name, Headers).
