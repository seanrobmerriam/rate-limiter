%% GET and DELETE /v1/policies/{name}/buckets/{key}
-module(rl_bucket_h).

-export([init/2]).

-spec init(cowboy_req:req(), term()) -> {ok, cowboy_req:req(), term()}.
init(Req, State) ->
    Name = cowboy_req:binding(name, Req),
    Key = cowboy_req:binding(key, Req),
    Resp = case rl_validate:key(Key) of
        ok -> handle(cowboy_req:method(Req), Name, Key, Req);
        {error, Detail} -> rl_reply:problem(validation, Detail, Req)
    end,
    {ok, Resp, State}.

handle(<<"GET">>, Name, Key, Req) ->
    case rl_store:peek(Name, Key, rl_clock:now_ms()) of
        {ok, #{capacity := C}, #{remaining := Remaining, reset_after_ms := Reset}} ->
            rl_reply:json(200, rl_reply:object([{policy, Name}, {key, Key}, {limit, C},
                                                {remaining, Remaining},
                                                {reset_after_ms, Reset}]), Req);
        {error, not_found} ->
            rl_policy_h:not_found(Name, Req)
    end;
handle(<<"DELETE">>, Name, Key, Req) ->
    case rl_store:reset(Name, Key) of
        ok -> rl_reply:no_content(Req);
        {error, not_found} -> rl_policy_h:not_found(Name, Req)
    end;
handle(_, _Name, _Key, Req) ->
    rl_reply:method_not_allowed(<<"GET, DELETE">>, Req).
