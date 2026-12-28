%% POST /v1/policies/{name}/buckets/{key}/take
-module(rl_take_h).

-export([init/2]).

-spec init(cowboy_req:req(), term()) -> {ok, cowboy_req:req(), term()}.
init(Req, State) ->
    Resp = case cowboy_req:method(Req) of
        <<"POST">> -> take(Req);
        _ -> rl_reply:method_not_allowed(<<"POST">>, Req)
    end,
    {ok, Resp, State}.

take(Req0) ->
    Name = cowboy_req:binding(name, Req0),
    Key = cowboy_req:binding(key, Req0),
    maybe
        ok ?= validation(rl_validate:key(Key), Req0),
        {ok, IdemKey} ?= validation(rl_validate:idempotency_key(
                                      cowboy_req:header(<<"idempotency-key">>, Req0)), Req0),
        {ok, Body, Req} ?= rl_body:read_object(Req0),
        {ok, Cost} ?= validation(rl_validate:take(Body), Req),
        decide(Name, Key, Cost, IdemKey, Req)
    else
        {error, Kind, Detail, ErrReq} -> rl_reply:problem(Kind, Detail, ErrReq)
    end.

decide(Name, Key, Cost, IdemKey, Req0) ->
    case rl_store:take(Name, Key, Cost, rl_clock:now_ms(), IdemKey) of
        {Outcome, C, Info, Replayed} ->
            Req = case Replayed of
                      true -> cowboy_req:set_resp_header(<<"idempotent-replayed">>, <<"true">>, Req0);
                      false -> Req0
                  end,
            reply(Outcome, Info, decision(Outcome, Name, Key, Cost, C, Info), Req);
        {error, idempotency_conflict} ->
            rl_reply:problem(conflict, [<<"Idempotency-Key ">>, IdemKey,
                                        <<" was used for a different request">>], Req0);
        {error, not_found} ->
            rl_policy_h:not_found(Name, Req0);
        {error, {invalid_cost, C}} ->
            rl_reply:problem(validation, [<<"cost must be an integer from 1 to ">>,
                                          integer_to_binary(C)], Req0)
    end.

decision(Outcome, Name, Key, Cost, Capacity,
         #{remaining := Remaining, retry_after_ms := Retry, reset_after_ms := Reset}) ->
    rl_reply:object([{allowed, Outcome =:= allowed},
                     {policy, Name},
                     {key, Key},
                     {cost, Cost},
                     {limit, Capacity},
                     {remaining, Remaining},
                     {retry_after_ms, Retry},
                     {reset_after_ms, Reset}]).

reply(allowed, _Info, Decision, Req) ->
    rl_reply:json(200, Decision, Req);
reply(denied, #{retry_after_ms := Retry}, Decision, Req) ->
    Seconds = (Retry + 999) div 1000,
    rl_reply:json(429, #{<<"retry-after">> => integer_to_binary(Seconds)}, Decision, Req).

validation(ok, _Req) -> ok;
validation({ok, _} = Ok, _Req) -> Ok;
validation({error, Detail}, Req) -> {error, validation, Detail, Req}.
