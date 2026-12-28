-module(rl_health_h).

-export([init/2]).

-spec init(cowboy_req:req(), term()) -> {ok, cowboy_req:req(), term()}.
init(Req, State) ->
    {ok, rl_reply:json(200, #{status => ok}, Req), State}.
