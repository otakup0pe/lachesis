-module(lachesis_request_tests).

-include_lib("eunit/include/eunit.hrl").

%% Route ids are per-test on purpose. Rate limiters and circuit breakers
%% are processes keyed by route id in ETS, and that registry lives as
%% long as the application, so a shared id would carry a drained token
%% bucket or a tripped breaker from one test into the next.
-define(LIMITED_ROUTE, request_limited_route).
-define(BREAKER_ROUTE, request_breaker_route).
-define(RETRY_ROUTE, request_retry_route).
-define(NO_RETRY_ROUTE, request_no_retry_route).
-define(POLICY_ROUTE, request_policy_route).
-define(CREDITS_ROUTE, request_credits_route).
-define(CAPABILITY_ROUTE, request_capability_route).
-define(ISOLATION_TRIPPED_ROUTE, request_isolation_tripped_route).
-define(ISOLATION_HEALTHY_ROUTE, request_isolation_healthy_route).

%% A refill or a reset that cannot fire during the suite removes the
%% wall clock from the assertions: the bucket and the breaker only move
%% when a request moves them.
-define(NO_REFILL, 3600000).
-define(NO_RESET, 3600000).

%% These exercise lachesis:chat/3 rather than the limiter and breaker
%% primitives. A route wired straight to its adapter, with no limiter or
%% breaker in front of it, is indistinguishable from a correct one when
%% the primitives are called directly.
core_orchestration_test_() ->
    {setup,
     fun setup/0,
     fun teardown/1,
     fun(_) -> [
         ?_test(limiter_is_consulted_before_the_provider()),
         ?_test(breaker_is_consulted_before_the_provider()),
         ?_test(retryable_error_is_retried_by_the_core()),
         ?_test(malformed_retry_budget_is_rejected_before_io()),
         ?_test(upstream_backpressure_does_not_trip_breakers()),
         ?_test(unclassified_503_counts_as_a_failure()),
         ?_test(retry_policy_does_not_reach_the_backend()),
         ?_test(deterministic_error_is_not_retried()),
         ?_test(insufficient_credits_holds_the_route_open()),
         ?_test(capability_admission_precedes_io()),
         ?_test(routes_fail_independently())
     ] end}.

%% Only the keys under test are set; the rest stay on the shipped
%% defaults. Both are scoped per_route because one application env
%% serves every route in the suite -- a global max_tokens of 1 would
%% starve the retry test, and a global failure_threshold of 1 would trip
%% breakers the other tests need closed.
setup() ->
    application:set_env(
        lachesis, rate_limiter_opts,
        #{per_route => #{
            ?LIMITED_ROUTE => #{
                max_tokens => 1,
                refill_interval => ?NO_REFILL}}}),
    application:set_env(
        lachesis, circuit_breaker_opts,
        #{per_route => #{
            ?BREAKER_ROUTE => #{
                failure_threshold => 2,
                reset_timeout => ?NO_RESET},
            ?ISOLATION_TRIPPED_ROUTE => #{
                failure_threshold => 1,
                reset_timeout => ?NO_RESET}}}),
    {ok, Apps} = application:ensure_all_started(lachesis),
    Apps.

teardown(Apps) ->
    lists:foreach(fun application:stop/1, lists:reverse(Apps)),
    application:unset_env(lachesis, rate_limiter_opts),
    application:unset_env(lachesis, circuit_breaker_opts),
    lachesis_fake_backend:reset().

limiter_is_consulted_before_the_provider() ->
    Route = route(?LIMITED_ROUTE),
    ok = lachesis_fake_backend:script([]),
    ?assertMatch({ok, _}, lachesis:chat(Route, messages(), #{})),
    ?assertEqual(1, lachesis_fake_backend:calls()),
    {error, Error} = lachesis:chat(Route, messages(), #{}),
    ?assertEqual(rate_limited, erl_llm:error_type(Error)),
    ?assertEqual(local, maps:get(source, erl_llm:error_metadata(Error))),
    ?assertEqual(1, lachesis_fake_backend:calls()).

%% Two upstream attempts against failure_threshold 2: one call plus one
%% core-owned retry.
breaker_is_consulted_before_the_provider() ->
    Route = route(?BREAKER_ROUTE),
    ok = lachesis_fake_backend:script([{error, timeout}, {error, timeout}]),
    {error, Upstream} = lachesis:chat(Route, messages(), retry_opts(1)),
    ?assertEqual(timeout, erl_llm:error_type(Upstream)),
    ?assertEqual(2, lachesis_fake_backend:calls()),
    ok = await_open(model_breaker(Route)),
    {error, Error} = lachesis:chat(Route, messages(), retry_opts(1)),
    ?assertEqual(circuit_open, erl_llm:error_type(Error)),
    ?assertEqual(2, lachesis_fake_backend:calls()).

retryable_error_is_retried_by_the_core() ->
    Route = route(?RETRY_ROUTE),
    ok = lachesis_fake_backend:script([{error, rate_limited}, ok]),
    ?assertMatch({ok, _}, lachesis:chat(Route, messages(), retry_opts(1))),
    ?assertEqual(2, lachesis_fake_backend:calls()).

malformed_retry_budget_is_rejected_before_io() ->
    Route = route(request_bad_retry_route),
    ok = lachesis_fake_backend:script([]),
    lists:foreach(
        fun(Opts) ->
            {error, Error} = lachesis:chat(Route, messages(), Opts),
            ?assertEqual(invalid_request, erl_llm:error_type(Error)),
            ?assertMatch({invalid_retry_policy, _},
                         maps:get(reason, erl_llm:error_metadata(Error)))
        end,
        [#{max_retries => <<"2">>}, #{max_retries => -1}, #{backoff => invalid}]),
    ?assertEqual(0, lachesis_fake_backend:calls()).

upstream_backpressure_does_not_trip_breakers() ->
    Route = route(request_saturated_route),
    Saturated = {error, overloaded, 503, #{retry_after_ms => 1}},
    ok = lachesis_fake_backend:script([Saturated, Saturated]),
    {error, Error} = lachesis:chat(Route, messages(), retry_opts(1)),
    ?assertEqual(overloaded, erl_llm:error_type(Error)),
    ?assertEqual(503, erl_llm:error_code(Error)),
    ?assertEqual(2, lachesis_fake_backend:calls()),
    ?assertEqual(0, maps:get(failure_count,
                             lachesis_circuit_breaker:info(model_breaker(Route)))),
    ?assertEqual(0, maps:get(failure_count,
                             lachesis_circuit_breaker:info(route_breaker(Route)))),
    ?assertMatch({ok, _}, lachesis:chat(Route, messages(), retry_opts(0))).

unclassified_503_counts_as_a_failure() ->
    Route = route(request_unhealthy_route),
    ok = lachesis_fake_backend:script([{error, server_error, 503, #{}}]),
    {error, Error} = lachesis:chat(Route, messages(), retry_opts(0)),
    ?assertEqual(server_error, erl_llm:error_type(Error)),
    ?assertEqual(1, maps:get(failure_count,
                             lachesis_circuit_breaker:info(model_breaker(Route)))).

retry_policy_does_not_reach_the_backend() ->
    Route = route(?POLICY_ROUTE),
    ok = lachesis_fake_backend:script([]),
    {ok, Response} = lachesis:chat(Route, messages(), retry_opts(2)),
    {ok, #{opts := SeenOpts}} = erl_llm:provider_data(Response, fake),
    ?assertNot(maps:is_key(max_retries, SeenOpts)),
    ?assertNot(maps:is_key(backoff, SeenOpts)),
    ?assertEqual(1, lachesis_fake_backend:calls()).

deterministic_error_is_not_retried() ->
    Route = route(?NO_RETRY_ROUTE),
    ok = lachesis_fake_backend:script([{error, invalid_request}]),
    {error, Error} = lachesis:chat(Route, messages(), retry_opts(1)),
    ?assertEqual(invalid_request, erl_llm:error_type(Error)),
    ?assertEqual(1, lachesis_fake_backend:calls()).

%% An enforced spend limit is durable, so the route stays shut until it
%% is released rather than until a reset timer expires.
insufficient_credits_holds_the_route_open() ->
    Route = route(?CREDITS_ROUTE),
    ok = lachesis_fake_backend:script([{error, insufficient_credits}]),
    {error, Upstream} = lachesis:chat(Route, messages(), retry_opts(1)),
    ?assertEqual(insufficient_credits, erl_llm:error_type(Upstream)),
    ?assertEqual(1, lachesis_fake_backend:calls()),
    {error, Held} = lachesis:chat(Route, messages(), retry_opts(1)),
    ?assertEqual(circuit_open, erl_llm:error_type(Held)),
    ?assertEqual(true, maps:get(held, erl_llm:error_metadata(Held))),
    ?assertEqual(1, lachesis_fake_backend:calls()),
    ok = lachesis_circuit_breaker:release(route_breaker(Route)),
    ?assertMatch({ok, _}, lachesis:chat(Route, messages(), retry_opts(1))),
    ?assertEqual(2, lachesis_fake_backend:calls()).

capability_admission_precedes_io() ->
    Route = route(?CAPABILITY_ROUTE, [chat]),
    ok = lachesis_fake_backend:script([]),
    Tool = erl_llm:new_tool(#{name => <<"lookup">>}),
    {error, Error} = lachesis:chat(Route, messages(), #{tools => [Tool]}),
    ?assertEqual(unsupported_capability, erl_llm:error_type(Error)),
    ?assertEqual(tools, maps:get(capability, erl_llm:error_metadata(Error))),
    ?assertEqual(0, lachesis_fake_backend:calls()).

routes_fail_independently() ->
    Tripped = route(?ISOLATION_TRIPPED_ROUTE),
    Healthy = route(?ISOLATION_HEALTHY_ROUTE),
    ok = lachesis_fake_backend:script([{error, timeout}]),
    {error, Upstream} = lachesis:chat(Tripped, messages(), retry_opts(0)),
    ?assertEqual(timeout, erl_llm:error_type(Upstream)),
    ok = await_open(model_breaker(Tripped)),
    {error, Open} = lachesis:chat(Tripped, messages(), retry_opts(0)),
    ?assertEqual(circuit_open, erl_llm:error_type(Open)),
    ?assertEqual(1, lachesis_fake_backend:calls()),
    ?assertMatch({ok, _}, lachesis:chat(Healthy, messages(), retry_opts(0))),
    ?assertEqual(2, lachesis_fake_backend:calls()).

route(Id) ->
    route(Id, lachesis_fake_backend:capabilities()).

route(Id, Capabilities) ->
    {ok, Route} = lachesis:route(#{
        id => Id,
        provider => fake,
        backend => lachesis_fake_backend,
        endpoint => <<>>,
        endpoint_id => default,
        credential_scope => request_tests,
        model => <<"fake/model">>,
        capabilities => Capabilities
    }),
    Route.

messages() ->
    [erl_llm:new_message(#{role => user, content => <<"hi">>})].

%% The retry path is under test, the sleep is not: a one millisecond
%% base and cap keep the core's backoff out of the runtime.
retry_opts(MaxRetries) ->
    #{max_retries => MaxRetries, backoff => #{base_ms => 1, max_ms => 1, jitter => 0}}.

model_breaker(Route) ->
    lachesis_circuit_breaker_sup:ensure(
        lachesis_route:id(Route), lachesis_route:model(Route), chat).

route_breaker(Route) ->
    lachesis_circuit_breaker_sup:ensure_route(lachesis_route:id(Route)).

%% A failure is recorded by cast, so the transition is not ordered
%% against the chat return; yield until the breaker reports it rather
%% than giving the transition a deadline. half_open and held_open are
%% failures of the premise, not states to wait through: neither refuses
%% the next request the way this test needs it refused.
await_open(Breaker) ->
    case lachesis_circuit_breaker:state(Breaker) of
        open ->
            ok;
        closed ->
            erlang:yield(),
            await_open(Breaker);
        half_open ->
            error({breaker_reset_before_assertion, Breaker});
        held_open ->
            error({breaker_held_rather_than_tripped, Breaker})
    end.
