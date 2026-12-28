%% GET /v1/policies
-module(rl_policies_h).

-export([init/2]).

-spec init(cowboy_req:req(), term()) -> {ok, cowboy_req:req(), term()}.
init(Req, State) ->
    Resp = case cowboy_req:method(Req) of
        <<"GET">> ->
            Policies = [rl_policy_h:to_json(P) || P <- rl_store:list_policies()],
            rl_reply:json(200, #{policies => Policies}, Req);
        _ ->
            rl_reply:method_not_allowed(<<"GET">>, Req)
    end,
    {ok, Resp, State}.
