%% GET, PUT and DELETE /v1/policies/{name}
-module(rl_policy_h).

-export([init/2, to_json/1, not_found/2]).

-spec init(cowboy_req:req(), term()) -> {ok, cowboy_req:req(), term()}.
init(Req, State) ->
    Name = cowboy_req:binding(name, Req),
    {ok, handle(cowboy_req:method(Req), Name, Req), State}.

handle(<<"GET">>, Name, Req) ->
    case rl_store:get_policy(Name) of
        {ok, Policy} -> rl_reply:json(200, to_json(Policy), Req);
        {error, not_found} -> not_found(Name, Req)
    end;
handle(<<"PUT">>, Name, Req0) ->
    maybe
        ok ?= validation(rl_validate:policy_name(Name), Req0),
        {ok, Body, Req} ?= rl_body:read_object(Req0),
        ok ?= required(Body, Req),
        {ok, Settings} ?= validation(rl_validate:policy(Body), Req),
        {Result, Policy} = rl_store:put_policy(Name, Settings, rl_clock:now_ms()),
        Status = case Result of created -> 201; replaced -> 200 end,
        rl_reply:json(Status, to_json(Policy), Req)
    else
        {error, Kind, Detail, ErrReq} -> rl_reply:problem(Kind, Detail, ErrReq)
    end;
handle(<<"DELETE">>, Name, Req) ->
    case rl_store:delete_policy(Name) of
        ok -> rl_reply:no_content(Req);
        {error, not_found} -> not_found(Name, Req)
    end;
handle(_, _Name, Req) ->
    rl_reply:method_not_allowed(<<"GET, PUT, DELETE">>, Req).

required(none, Req) -> {error, bad_request, <<"A JSON body is required">>, Req};
required(_, _Req) -> ok.

validation(ok, _Req) -> ok;
validation({ok, _} = Ok, _Req) -> Ok;
validation({error, Detail}, Req) -> {error, validation, Detail, Req}.

-spec to_json(rl_store:policy()) -> rl_reply:object().
to_json(#{name := N, capacity := C, refill_tokens := R, refill_interval_ms := I,
          created_at := Created, updated_at := Updated}) ->
    rl_reply:object([{name, N}, {capacity, C}, {refill_tokens, R}, {refill_interval_ms, I},
                     {created_at, rl_reply:timestamp(Created)},
                     {updated_at, rl_reply:timestamp(Updated)}]).

-spec not_found(binary(), cowboy_req:req()) -> cowboy_req:req().
not_found(Name, Req) ->
    rl_reply:problem(not_found, [<<"No policy named ">>, Name], Req).
