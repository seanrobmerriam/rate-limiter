%% Properties of the token bucket, checked with PropEr over random policies,
%% costs and timelines. Run by `rebar3 eunit`.
-module(rl_bucket_prop_tests).

-include_lib("proper/include/proper.hrl").
-include_lib("eunit/include/eunit.hrl").

-define(NUMTESTS, 1000).

properties_test_() ->
    [{atom_to_list(Name), {timeout, 60, fun() -> check(Name) end}}
     || Name <- [prop_level_stays_in_bounds,
                 prop_take_spends_exactly_cost,
                 prop_retry_after_is_exact,
                 prop_reset_after_is_exact,
                 prop_never_allows_more_than_burst_plus_refill,
                 prop_clock_going_back_never_adds,
                 prop_policy_change_never_grants_tokens]].

check(Name) ->
    ?assert(proper:quickcheck(?MODULE:Name(), [{numtests, ?NUMTESTS}, {to_file, user}])).

%%% Generators

policy() ->
    ?LET({Cap, Tokens, Interval},
         {range(1, 1000), range(1, 1000), range(1, 100000)},
         #{capacity => Cap, refill_tokens => Tokens, refill_interval_ms => Interval}).

%% A bucket reached by a random history of takes under a policy.
history(Policy) ->
    list({range(0, 5000), range(1, maps:get(capacity, Policy))}).

replay(Policy, Steps) ->
    lists:foldl(fun({Dt, Cost}, {B, Now}) ->
                        T = Now + Dt,
                        case rl_bucket:take(Policy, B, Cost, T) of
                            {allowed, B1, _} -> {B1, T};
                            {denied, _} -> {B, T}
                        end
                end, {undefined, 0}, Steps).

policy_and_bucket() ->
    ?LET(P, policy(),
         ?LET(Steps, history(P),
              begin {B, Now} = replay(P, Steps), {P, B, Now} end)).

%%% Properties

prop_level_stays_in_bounds() ->
    ?FORALL({{P, B, Now}, Dt}, {policy_and_bucket(), range(0, 1000000)},
            begin
                #{remaining := R, reset_after_ms := Reset} = rl_bucket:peek(P, B, Now + Dt),
                R >= 0 andalso R =< maps:get(capacity, P) andalso Reset >= 0
            end).

prop_take_spends_exactly_cost() ->
    ?FORALL({P, B, Now}, policy_and_bucket(),
            ?FORALL(Cost, range(1, maps:get(capacity, P)),
                    begin
                        Before = rl_bucket:level(P, B, Now),
                        I = maps:get(refill_interval_ms, P),
                        case rl_bucket:take(P, B, Cost, Now) of
                            {allowed, B1, _} ->
                                Before >= Cost * I andalso
                                    rl_bucket:level(P, B1, Now) =:= Before - Cost * I;
                            {denied, _} ->
                                Before < Cost * I
                        end
                    end)).

prop_retry_after_is_exact() ->
    ?FORALL({P, B, Now}, policy_and_bucket(),
            ?FORALL(Cost, range(1, maps:get(capacity, P)),
                    case rl_bucket:take(P, B, Cost, Now) of
                        {allowed, _, #{retry_after_ms := 0}} ->
                            true;
                        {denied, #{retry_after_ms := Wait}} ->
                            Wait > 0 andalso
                                element(1, rl_bucket:take(P, B, Cost, Now + Wait - 1)) =:= denied andalso
                                element(1, rl_bucket:take(P, B, Cost, Now + Wait)) =:= allowed
                    end)).

prop_reset_after_is_exact() ->
    ?FORALL({P, B, Now}, policy_and_bucket(),
            begin
                #{reset_after_ms := Reset} = rl_bucket:peek(P, B, Now),
                rl_bucket:is_full(P, B, Now + Reset) andalso
                    (Reset =:= 0 orelse not rl_bucket:is_full(P, B, Now + Reset - 1))
            end).

%% Over any window of W milliseconds starting from a full bucket, the tokens
%% allowed are at most capacity + floor(W * refill_tokens / interval).
prop_never_allows_more_than_burst_plus_refill() ->
    ?FORALL(P, policy(),
            ?FORALL(Steps, history(P),
                    begin
                        #{capacity := C, refill_tokens := R, refill_interval_ms := I} = P,
                        {_, End, Allowed} =
                            lists:foldl(fun({Dt, Cost}, {B, Now, Sum}) ->
                                                T = Now + Dt,
                                                case rl_bucket:take(P, B, Cost, T) of
                                                    {allowed, B1, _} -> {B1, T, Sum + Cost};
                                                    {denied, _} -> {B, T, Sum}
                                                end
                                        end, {undefined, 0, 0}, Steps),
                        Allowed =< C + (End * R) div I
                    end)).

prop_clock_going_back_never_adds() ->
    ?FORALL({{P, B, Now}, Back, Cost}, {policy_and_bucket(), range(1, 100000), range(1, 1000)},
            begin
                Level = rl_bucket:level(P, B, Now),
                Earlier = max(0, Now - Back),
                C = min(Cost, maps:get(capacity, P)),
                LaterBucket = case rl_bucket:take(P, B, C, Earlier) of
                                  {allowed, B1, _} -> B1;
                                  {denied, _} -> B
                              end,
                rl_bucket:level(P, B, Earlier) =< Level andalso
                    %% Taking while the clock is behind must not make the
                    %% bucket fuller than it was at Now.
                    rl_bucket:level(P, LaterBucket, Now) =< Level
            end).

%% Restating a policy can shrink the tokens a bucket held when it was last
%% written, but never add any. (Refill after that point follows the new
%% policy's rate, which may be faster.)
prop_policy_change_never_grants_tokens() ->
    ?FORALL({{P, B, _Now}, P2}, {policy_and_bucket(), policy()},
            %% A bucket that was never used is full under any policy, so only
            %% buckets with a history are compared.
            ?IMPLIES(B =/= undefined,
                     begin
                         T = maps:get(updated_ms, B),
                         #{remaining := Before} = rl_bucket:peek(P, B, T),
                         #{remaining := After} = rl_bucket:peek(P2, B, T),
                         After =< Before
                     end)).
