-module(rl_not_found_h).

-export([init/2]).

-spec init(cowboy_req:req(), term()) -> {ok, cowboy_req:req(), term()}.
init(Req, State) ->
    {ok, rl_reply:problem(not_found, <<"No such route">>, Req), State}.
