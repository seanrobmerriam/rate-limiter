%% JSON responses and RFC 9457 problem details.
-module(rl_reply).

-export([json/3, json/4, problem/3, no_content/1, method_not_allowed/2, timestamp/1, object/1]).

%% A JSON object whose fields keep the given order, so responses read in the
%% same order as the spec. Plain maps work too, in no particular order.
-opaque object() :: {object, [{atom() | binary(), term()}]}.
-export_type([object/0]).

-type problem() :: bad_request | not_found | method_not_allowed | conflict
                 | unsupported_media_type | validation.
-export_type([problem/0]).

-spec json(cowboy:http_status(), term(), cowboy_req:req()) -> cowboy_req:req().
json(Status, Body, Req) ->
    json(Status, #{}, Body, Req).

-spec json(cowboy:http_status(), cowboy:http_headers(), term(), cowboy_req:req()) ->
    cowboy_req:req().
json(Status, Headers, Body, Req) ->
    cowboy_req:reply(Status, Headers#{<<"content-type">> => <<"application/json">>},
                     encode(Body), Req).

-spec object([{atom() | binary(), term()}]) -> object().
object(Fields) ->
    {object, Fields}.

encode(Term) ->
    json:encode(Term, fun encoder/2).

encoder({object, Fields}, Encode) -> json:encode_key_value_list(Fields, Encode);
encoder(Other, Encode) -> json:encode_value(Other, Encode).

-spec problem(problem(), iodata(), cowboy_req:req()) -> cowboy_req:req().
problem(Kind, Detail, Req) ->
    {Status, Slug, Title} = describe(Kind),
    Body = object([{type, <<"https://rate-limiter.dev/problems/", Slug/binary>>},
                   {title, Title},
                   {status, Status},
                   {detail, iolist_to_binary(Detail)}]),
    cowboy_req:reply(Status, #{<<"content-type">> => <<"application/problem+json">>},
                     encode(Body), Req).

-spec no_content(cowboy_req:req()) -> cowboy_req:req().
no_content(Req) ->
    cowboy_req:reply(204, #{}, Req).

%% Allow lists the methods the route does support.
-spec method_not_allowed(binary(), cowboy_req:req()) -> cowboy_req:req().
method_not_allowed(Allow, Req) ->
    Method = cowboy_req:method(Req),
    problem(method_not_allowed, [Method, <<" is not supported here">>],
            cowboy_req:set_resp_header(<<"allow">>, Allow, Req)).

%% RFC 3339 in UTC with milliseconds, e.g. 2026-12-28T07:10:00.123Z.
-spec timestamp(integer()) -> binary().
timestamp(Ms) ->
    list_to_binary(calendar:system_time_to_rfc3339(Ms, [{unit, millisecond}, {offset, "Z"}])).

describe(bad_request) -> {400, <<"bad-request">>, <<"Bad request">>};
describe(not_found) -> {404, <<"not-found">>, <<"Not found">>};
describe(method_not_allowed) -> {405, <<"method-not-allowed">>, <<"Method not allowed">>};
describe(conflict) -> {409, <<"conflict">>, <<"Conflict">>};
describe(unsupported_media_type) -> {415, <<"unsupported-media-type">>, <<"Unsupported media type">>};
describe(validation) -> {422, <<"validation">>, <<"Validation failed">>}.
