%% Reads and decodes JSON request bodies.
-module(rl_body).

-export([read_object/1]).

-define(MAX_BODY, 65536).

%% Returns the decoded object, `none` for an empty body, or the problem to
%% answer with.
-spec read_object(cowboy_req:req()) ->
    {ok, map() | none, cowboy_req:req()}
    | {error, rl_reply:problem(), binary(), cowboy_req:req()}.
read_object(Req0) ->
    case read_all(Req0, <<>>) of
        {too_large, Req} ->
            {error, bad_request, <<"Body is larger than 64 KiB">>, Req};
        {<<>>, Req} ->
            {ok, none, Req};
        {Body, Req} ->
            case is_json(cowboy_req:header(<<"content-type">>, Req)) of
                false -> {error, unsupported_media_type, <<"Send the body as application/json">>, Req};
                true -> decode(Body, Req)
            end
    end.

read_all(Req0, Acc) ->
    {More, Data, Req} = cowboy_req:read_body(Req0, #{length => ?MAX_BODY}),
    Body = <<Acc/binary, Data/binary>>,
    if
        byte_size(Body) > ?MAX_BODY -> {too_large, Req};
        More =:= more -> read_all(Req, Body);
        true -> {Body, Req}
    end.

is_json(undefined) ->
    false;
is_json(ContentType) ->
    case cow_http_hd:parse_content_type(ContentType) of
        {<<"application">>, <<"json">>, _} -> true;
        _ -> false
    end.

decode(Body, Req) ->
    try json:decode(Body) of
        Map when is_map(Map) -> {ok, Map, Req};
        _ -> {error, bad_request, <<"Body must be a JSON object">>, Req}
    catch
        error:_ -> {error, bad_request, <<"Body is not valid JSON">>, Req}
    end.
