-module(lachesis_route_state_tests).

-include_lib("eunit/include/eunit.hrl").

%% Route ids are per-test on purpose: the primitives are processes
%% keyed by route id in a registry that lives as long as the
%% application, so a shared id would carry one test's state into the
%% next.
-define(UNUSED_ROUTE, route_state_unused_route).
-define(READ_ROUTE, route_state_read_route).
-define(RESET_ROUTE, route_state_reset_route).
-define(BREAKER_ROUTE, route_state_breaker_route).
-define(QUOTA_ROUTE, route_state_quota_route).
-define(DRAIN_ROUTE, route_state_drain_route).
-define(IDENTITY_ROUTE, route_state_identity_route).
-define(REJECT_ROUTE, route_state_reject_route).
-define(SENSITIVITY_ROUTE, route_state_sensitivity_route).

%% A refill or a reset that cannot fire during the suite removes the
%% wall clock from the assertions.
-define(NO_REFILL, 3600000).
-define(NO_RESET, 3600000).

%% `in_flight_opts' is deliberately absent: these tests also pin that
%% an unconfigured route is uncapped and has no semaphore process.
route_state_test_() ->
    {setup,
     fun setup/0,
     fun teardown/1,
     fun(_) -> [
         ?_test(an_unused_route_has_no_state()),
         ?_test(route_state_reports_live_primitives()),
         ?_test(reset_rebuilds_from_current_configuration()),
         ?_test(reset_discards_a_tripped_breaker()),
         ?_test(reconfigure_keeps_the_bucket_accounting()),
         ?_test(lowering_the_cap_lets_holders_drain()),
         ?_test(reconfigure_refuses_route_identity()),
         ?_test(reconfigure_refuses_unknown_and_invalid_options()),
         ?_test(reconfigure_changes_breaker_sensitivity())
     ] end}.

setup() ->
    application:set_env(
        lachesis, rate_limiter_opts,
        #{max_tokens => 10,
          refill_interval => ?NO_REFILL,
          per_route => #{
              ?READ_ROUTE => #{max_tokens => 5},
              ?RESET_ROUTE => #{max_tokens => 2},
              ?QUOTA_ROUTE => #{max_tokens => 4}}}),
    application:set_env(
        lachesis, circuit_breaker_opts,
        #{per_route => #{
              ?BREAKER_ROUTE => #{
                  failure_threshold => 1, reset_timeout => ?NO_RESET}}}),
    {ok, Apps} = application:ensure_all_started(lachesis),
    Apps.

teardown(Apps) ->
    lists:foreach(fun application:stop/1, lists:reverse(Apps)),
    application:unset_env(lachesis, rate_limiter_opts),
    application:unset_env(lachesis, circuit_breaker_opts),
    lachesis_fake_backend:reset().

an_unused_route_has_no_state() ->
    ?assertEqual(ok, lachesis:reset_route(?UNUSED_ROUTE)),
    State = lachesis:route_state(?UNUSED_ROUTE),
    ?assertEqual(?UNUSED_ROUTE, maps:get(route, State)),
    ?assertEqual(undefined, maps:get(rate_limiter, State)),
    ?assertEqual(undefined, maps:get(in_flight, State)),
    ?assertEqual(undefined, maps:get(route_breaker, State)),
    ?assertEqual([], maps:get(model_breakers, State)),
    ?assertEqual(not_found, lachesis_rate_limiter_sup:find(?UNUSED_ROUTE)),
    ?assertEqual(not_found, lachesis_in_flight_sup:find(?UNUSED_ROUTE)),
    ?assertEqual(
        not_found, lachesis_circuit_breaker_sup:find_route(?UNUSED_ROUTE)).

route_state_reports_live_primitives() ->
    Route = route(?READ_ROUTE),
    ok = lachesis_fake_backend:script([]),
    ?assertMatch({ok, _}, lachesis:chat(Route, messages(), retry_opts(0))),
    State = lachesis:route_state(?READ_ROUTE),
    ?assertEqual(
        #{max_tokens => 5, tokens => 4, refill_interval => ?NO_REFILL},
        maps:get(rate_limiter, State)),
    ?assertEqual(undefined, maps:get(in_flight, State)),
    ?assertEqual(closed, maps:get(state, maps:get(route_breaker, State))),
    [ModelBreaker] = maps:get(model_breakers, State),
    ?assertEqual(?READ_ROUTE, maps:get(route, ModelBreaker)),
    ?assertEqual(<<"fake/model">>, maps:get(model, ModelBreaker)),
    ?assertEqual(chat, maps:get(op, ModelBreaker)).

%% A primitive reads its configuration once, when it is built, so
%% changing configuration takes effect only after the route is reset.
reset_rebuilds_from_current_configuration() ->
    Route = route(?RESET_ROUTE),
    ok = lachesis_fake_backend:script([]),
    ?assertMatch({ok, _}, lachesis:chat(Route, messages(), retry_opts(0))),
    ?assertMatch(
        #{max_tokens := 2, tokens := 1}, limiter_state(?RESET_ROUTE)),
    ok = set_limiter_config(?RESET_ROUTE, #{max_tokens => 7}),
    ?assertMatch(
        #{max_tokens := 2, tokens := 1}, limiter_state(?RESET_ROUTE)),
    ok = lachesis:reset_route(?RESET_ROUTE),
    ?assertEqual(undefined, limiter_state(?RESET_ROUTE)),
    ?assertMatch({ok, _}, lachesis:chat(Route, messages(), retry_opts(0))),
    ?assertMatch(
        #{max_tokens := 7, tokens := 6}, limiter_state(?RESET_ROUTE)).

reset_discards_a_tripped_breaker() ->
    Route = route(?BREAKER_ROUTE),
    ok = lachesis_fake_backend:script([{error, timeout}]),
    {error, Upstream} = lachesis:chat(Route, messages(), retry_opts(0)),
    ?assertEqual(timeout, erl_llm:error_type(Upstream)),
    ok = await_open(model_breaker(Route)),
    {error, Open} = lachesis:chat(Route, messages(), retry_opts(0)),
    ?assertEqual(circuit_open, erl_llm:error_type(Open)),
    ok = lachesis:reset_route(?BREAKER_ROUTE),
    State = lachesis:route_state(?BREAKER_ROUTE),
    ?assertEqual(undefined, maps:get(route_breaker, State)),
    ?assertEqual([], maps:get(model_breakers, State)),
    ok = lachesis_fake_backend:script([]),
    ?assertMatch({ok, _}, lachesis:chat(Route, messages(), retry_opts(0))).

%% Raising the ceiling must not hand out the refills that never
%% happened, and lowering it must not leave more tokens outstanding
%% than the operator just allowed.
reconfigure_keeps_the_bucket_accounting() ->
    Route = route(?QUOTA_ROUTE),
    ok = lachesis_fake_backend:script([]),
    ?assertMatch({ok, _}, lachesis:chat(Route, messages(), retry_opts(0))),
    ?assertMatch({ok, _}, lachesis:chat(Route, messages(), retry_opts(0))),
    ?assertMatch(
        #{max_tokens := 4, tokens := 2}, limiter_state(?QUOTA_ROUTE)),
    ?assertEqual(ok, lachesis:reconfigure_route(
        ?QUOTA_ROUTE, #{rate_limiter => #{max_tokens => 9}})),
    ?assertMatch(
        #{max_tokens := 9, tokens := 2}, limiter_state(?QUOTA_ROUTE)),
    ?assertEqual(ok, lachesis:reconfigure_route(
        ?QUOTA_ROUTE, #{rate_limiter => #{max_tokens => 1}})),
    ?assertMatch(
        #{max_tokens := 1, tokens := 1}, limiter_state(?QUOTA_ROUTE)).

%% Lowering the cap below what is in flight refuses new work and waits
%% for the holders to finish; it never evicts one.
lowering_the_cap_lets_holders_drain() ->
    ?assertEqual(unlimited, lachesis_in_flight_sup:ensure(?DRAIN_ROUTE)),
    ?assertEqual(ok, lachesis:reconfigure_route(
        ?DRAIN_ROUTE, #{in_flight => #{max_in_flight => 3}})),
    {ok, Semaphore} = lachesis_in_flight_sup:find(?DRAIN_ROUTE),
    First = hold_slot(Semaphore),
    Second = hold_slot(Semaphore),
    ?assertEqual(ok, lachesis:reconfigure_route(
        ?DRAIN_ROUTE, #{in_flight => #{max_in_flight => 1}})),
    ?assertEqual(
        #{max_in_flight => 1, in_flight => 2},
        lachesis_in_flight:info(Semaphore)),
    ?assert(is_process_alive(First)),
    ?assert(is_process_alive(Second)),
    ?assertEqual({error, overloaded}, acquire_elsewhere(Semaphore)),
    ok = release_slot(First),
    ok = await_in_flight(Semaphore, 1),
    ?assertEqual({error, overloaded}, acquire_elsewhere(Semaphore)),
    ok = release_slot(Second),
    ok = await_in_flight(Semaphore, 0),
    ?assertMatch({ok, _}, acquire_elsewhere(Semaphore)).

%% Provider, endpoint and credential scope are what the limiter and
%% breakers are keyed on. Letting a reconfigure repoint them would hand
%% one upstream's tripped breaker and half-spent bucket to another.
reconfigure_refuses_route_identity() ->
    ?assertEqual(
        {error, {immutable_route_field, provider}},
        lachesis:reconfigure_route(?IDENTITY_ROUTE, #{provider => other})),
    ?assertEqual(
        {error, {immutable_route_field, endpoint}},
        lachesis:reconfigure_route(
            ?IDENTITY_ROUTE, #{endpoint => <<"https://example.test">>})),
    ?assertEqual(
        {error, {immutable_route_field, endpoint_id}},
        lachesis:reconfigure_route(?IDENTITY_ROUTE, #{endpoint_id => eu})),
    ?assertEqual(
        {error, {immutable_route_field, credential_scope}},
        lachesis:reconfigure_route(
            ?IDENTITY_ROUTE, #{credential_scope => other})),
    ?assertEqual(
        {error, {immutable_route_field, model}},
        lachesis:reconfigure_route(
            ?IDENTITY_ROUTE, #{model => <<"other/model">>})),
    ?assertEqual(
        not_found, lachesis_rate_limiter_sup:find(?IDENTITY_ROUTE)).

%% A rejected option must not be applied in part, so nothing is built
%% for a route whose reconfigure never validated.
reconfigure_refuses_unknown_and_invalid_options() ->
    ?assertEqual(
        {error, {unknown_route_option, gravity}},
        lachesis:reconfigure_route(?REJECT_ROUTE, #{gravity => 9})),
    ?assertEqual(
        {error, {unknown_route_option, {rate_limiter, max_requests}}},
        lachesis:reconfigure_route(
            ?REJECT_ROUTE, #{rate_limiter => #{max_requests => 5}})),
    ?assertEqual(
        {error, {invalid_route_option, {rate_limiter, max_tokens}, 0}},
        lachesis:reconfigure_route(
            ?REJECT_ROUTE, #{rate_limiter => #{max_tokens => 0}})),
    ?assertEqual(
        {error, {invalid_route_option, {in_flight, max_in_flight}, none}},
        lachesis:reconfigure_route(
            ?REJECT_ROUTE, #{in_flight => #{max_in_flight => none}})),
    ?assertEqual(
        {error, {invalid_route_option, {route_breaker, failure_ratio}, 2.0}},
        lachesis:reconfigure_route(
            ?REJECT_ROUTE, #{route_breaker => #{failure_ratio => 2.0}})),
    ?assertEqual(
        {error, {invalid_route_option, rate_limiter, not_a_map}},
        lachesis:reconfigure_route(
            ?REJECT_ROUTE, #{rate_limiter => not_a_map})),
    ?assertEqual(not_found, lachesis_rate_limiter_sup:find(?REJECT_ROUTE)),
    ?assertEqual(not_found, lachesis_in_flight_sup:find(?REJECT_ROUTE)).

%% Thresholds change what the next outcome decides; the window and the
%% failures already counted survive the change.
reconfigure_changes_breaker_sensitivity() ->
    Route = route(?SENSITIVITY_ROUTE),
    ok = lachesis_fake_backend:script([{error, timeout}]),
    {error, Upstream} = lachesis:chat(Route, messages(), retry_opts(0)),
    ?assertEqual(timeout, erl_llm:error_type(Upstream)),
    ok = await_failure_count(model_breaker(Route), 1),
    ?assertEqual(ok, lachesis:reconfigure_route(
        ?SENSITIVITY_ROUTE,
        #{route_breaker => #{failure_ratio => 0.5, min_attempts => 4},
          model_breakers => #{failure_threshold => 9}})),
    State = lachesis:route_state(?SENSITIVITY_ROUTE),
    RouteBreaker = maps:get(route_breaker, State),
    ?assertEqual(0.5, maps:get(failure_ratio, RouteBreaker)),
    ?assertEqual(4, maps:get(min_attempts, RouteBreaker)),
    [ModelBreaker] = maps:get(model_breakers, State),
    ?assertEqual(9, maps:get(failure_threshold, ModelBreaker)),
    ?assertEqual(1, maps:get(failure_count, ModelBreaker)),
    ?assertEqual(closed, maps:get(state, ModelBreaker)).

%% -- Helpers -------------------------------------------------------------

route(Id) ->
    {ok, Route} = lachesis:route(#{
        id => Id,
        provider => fake,
        backend => lachesis_fake_backend,
        endpoint => <<>>,
        endpoint_id => default,
        credential_scope => route_state_tests,
        model => <<"fake/model">>,
        capabilities => lachesis_fake_backend:capabilities()
    }),
    Route.

messages() ->
    [erl_llm:new_message(#{role => user, content => <<"hi">>})].

retry_opts(MaxRetries) ->
    #{max_retries => MaxRetries, backoff => #{base_ms => 1, max_ms => 1, jitter => 0}}.

model_breaker(Route) ->
    lachesis_circuit_breaker_sup:ensure(
        lachesis_route:id(Route), lachesis_route:model(Route), chat).

limiter_state(RouteId) ->
    maps:get(rate_limiter, lachesis:route_state(RouteId)).

%% Each test owns its own route id, so a per-route edit is enough to
%% change one route's configuration without disturbing the others.
set_limiter_config(RouteId, Opts) ->
    All = application:get_env(lachesis, rate_limiter_opts, #{}),
    PerRoute = maps:get(per_route, All, #{}),
    Merged = maps:merge(maps:get(RouteId, PerRoute, #{}), Opts),
    application:set_env(
        lachesis, rate_limiter_opts,
        All#{per_route => PerRoute#{RouteId => Merged}}).

hold_slot(Semaphore) ->
    Test = self(),
    Holder = spawn(fun() -> hold(Test, Semaphore) end),
    receive {holding, Holder} -> Holder end.

hold(Test, Semaphore) ->
    {ok, Slot} = lachesis_in_flight:acquire(Semaphore),
    Test ! {holding, self()},
    receive
        release ->
            ok = lachesis_in_flight:release(Slot),
            Test ! {released, self()}
    end.

release_slot(Holder) ->
    Holder ! release,
    receive {released, Holder} -> ok end.

acquire_elsewhere(Semaphore) ->
    Test = self(),
    Pid = spawn(fun() ->
        Test ! {acquired, self(), lachesis_in_flight:acquire(Semaphore)}
    end),
    receive {acquired, Pid, Result} -> Result end.

%% Release is a cast and a reclaim is a monitor message, so neither is
%% ordered against a read from this process.
await_in_flight(Semaphore, Expected) ->
    case maps:get(in_flight, lachesis_in_flight:info(Semaphore)) of
        Expected ->
            ok;
        _Other ->
            erlang:yield(),
            await_in_flight(Semaphore, Expected)
    end.

await_failure_count(Breaker, Expected) ->
    case maps:get(failure_count, lachesis_circuit_breaker:info(Breaker)) of
        Expected ->
            ok;
        _Other ->
            erlang:yield(),
            await_failure_count(Breaker, Expected)
    end.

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
