-module(lachesis_in_flight_tests).

-include_lib("eunit/include/eunit.hrl").

%% Route ids are per-test on purpose. Limiters, semaphores and circuit
%% breakers are processes keyed by route id in a registry that lives as
%% long as the application, so a shared id would carry a held slot or a
%% tripped breaker from one test into the next.
-define(CAPPED_ROUTE, in_flight_capped_route).
-define(RELEASE_ROUTE, in_flight_release_route).
-define(CRASH_ROUTE, in_flight_crash_route).
-define(RAISE_ROUTE, in_flight_raise_route).
-define(BREAKER_ROUTE, in_flight_breaker_route).
-define(UNCAPPED_ROUTE, in_flight_uncapped_route).
-define(DEFAULT_CAP_ROUTE, in_flight_default_cap_route).

%% A refill or a reset that cannot fire during the suite removes the
%% wall clock from the assertions: the bucket and the breaker only move
%% when a request moves them.
-define(NO_REFILL, 3600000).
-define(NO_RESET, 3600000).

in_flight_test_() ->
    {setup,
     fun setup/0,
     fun teardown/1,
     fun(_) -> [
         ?_test(capacity_is_refused_before_quota()),
         ?_test(a_finished_request_returns_its_slot()),
         ?_test(a_killed_holder_loses_its_slot()),
         ?_test(a_crashing_provider_returns_the_slot()),
         ?_test(an_open_circuit_never_reaches_capacity()),
         ?_test(an_unlimited_route_has_no_semaphore()),
         ?_test(a_route_without_an_override_takes_the_default())
     ] end}.

setup() ->
    application:set_env(
        lachesis, in_flight_opts,
        #{max_in_flight => 2,
          per_route => #{
              ?CAPPED_ROUTE => #{max_in_flight => 1},
              ?RELEASE_ROUTE => #{max_in_flight => 1},
              ?CRASH_ROUTE => #{max_in_flight => 1},
              ?RAISE_ROUTE => #{max_in_flight => 1},
              ?BREAKER_ROUTE => #{max_in_flight => 1},
              ?UNCAPPED_ROUTE => #{max_in_flight => unlimited}}}),
    %% One token on the capped route makes "the bucket is untouched" an
    %% assertion rather than an approximation.
    application:set_env(
        lachesis, rate_limiter_opts,
        #{max_tokens => 10,
          refill_interval => ?NO_REFILL,
          per_route => #{?CAPPED_ROUTE => #{max_tokens => 1}}}),
    application:set_env(
        lachesis, circuit_breaker_opts,
        #{per_route => #{
              ?BREAKER_ROUTE => #{
                  failure_threshold => 1, reset_timeout => ?NO_RESET}}}),
    {ok, Apps} = application:ensure_all_started(lachesis),
    Apps.

teardown(Apps) ->
    lists:foreach(fun application:stop/1, lists:reverse(Apps)),
    application:unset_env(lachesis, in_flight_opts),
    application:unset_env(lachesis, rate_limiter_opts),
    application:unset_env(lachesis, circuit_breaker_opts),
    lachesis_fake_backend:reset().

%% Capacity is backpressure and the token bucket is quota. A request
%% that has no slot must say so without spending a token, which is what
%% the untouched bucket below pins down. `overloaded' is a retryable
%% type, so this also pins that the refusal is returned before the
%% retry loop rather than being retried into the cap.
capacity_is_refused_before_quota() ->
    Route = route(?CAPPED_ROUTE),
    Semaphore = lachesis_in_flight_sup:ensure(?CAPPED_ROUTE),
    Limiter = lachesis_rate_limiter_sup:ensure(?CAPPED_ROUTE),
    Holder = hold_slot(Semaphore),
    ok = lachesis_fake_backend:script([]),
    {error, Error} = lachesis:chat(Route, messages(), retry_opts(2)),
    ?assertEqual(overloaded, erl_llm:error_type(Error)),
    ?assertEqual(local, maps:get(source, erl_llm:error_metadata(Error))),
    ?assertEqual(?CAPPED_ROUTE, maps:get(route, erl_llm:error_metadata(Error))),
    ?assertEqual(0, lachesis_fake_backend:calls()),
    ?assertEqual(1, lachesis_rate_limiter:available(Limiter)),
    ok = release_slot(Holder),
    ok = await_in_flight(Semaphore, 0).

a_finished_request_returns_its_slot() ->
    Route = route(?RELEASE_ROUTE),
    ok = lachesis_fake_backend:script([]),
    ?assertMatch({ok, _}, lachesis:chat(Route, messages(), retry_opts(0))),
    Semaphore = lachesis_in_flight_sup:ensure(?RELEASE_ROUTE),
    ?assertEqual(0, in_flight(Semaphore)),
    ?assertMatch({ok, _}, lachesis:chat(Route, messages(), retry_opts(0))),
    ?assertEqual(0, in_flight(Semaphore)).

%% The holder is killed, so nothing it could have run reclaims the
%% slot -- only the semaphore's monitor can. A leaked slot here would
%% be permanent and invisible, which is why this is the case that
%% matters most.
a_killed_holder_loses_its_slot() ->
    Semaphore = lachesis_in_flight_sup:ensure(?CRASH_ROUTE),
    Holder = hold_slot(Semaphore),
    ?assertEqual(1, in_flight(Semaphore)),
    ?assertEqual({error, overloaded}, acquire_elsewhere(Semaphore)),
    MonRef = monitor(process, Holder),
    exit(Holder, kill),
    receive {'DOWN', MonRef, process, Holder, killed} -> ok end,
    ok = await_in_flight(Semaphore, 0),
    ?assertMatch({ok, _}, acquire_elsewhere(Semaphore)),
    ok = await_in_flight(Semaphore, 0).

%% A provider that raises rather than returning must not strand the
%% slot of the request it was serving.
a_crashing_provider_returns_the_slot() ->
    Route = route(?RAISE_ROUTE),
    ok = lachesis_fake_backend:script([{raise, provider_blew_up}]),
    ?assertError(
        provider_blew_up, lachesis:chat(Route, messages(), retry_opts(0))),
    Semaphore = lachesis_in_flight_sup:ensure(?RAISE_ROUTE),
    ?assertEqual(0, in_flight(Semaphore)),
    ok = lachesis_fake_backend:script([]),
    ?assertMatch({ok, _}, lachesis:chat(Route, messages(), retry_opts(0))).

%% Breakers come first, so an upstream that is already known unhealthy
%% cannot take capacity away from a route that might still be usable.
%% With the only slot held, a request on an open circuit still reports
%% the circuit rather than the cap.
an_open_circuit_never_reaches_capacity() ->
    Route = route(?BREAKER_ROUTE),
    ok = lachesis_fake_backend:script([{error, timeout}]),
    {error, Upstream} = lachesis:chat(Route, messages(), retry_opts(0)),
    ?assertEqual(timeout, erl_llm:error_type(Upstream)),
    ok = await_open(model_breaker(Route)),
    Semaphore = lachesis_in_flight_sup:ensure(?BREAKER_ROUTE),
    Holder = hold_slot(Semaphore),
    {error, Error} = lachesis:chat(Route, messages(), retry_opts(0)),
    ?assertEqual(circuit_open, erl_llm:error_type(Error)),
    ?assertEqual(1, in_flight(Semaphore)),
    ok = release_slot(Holder),
    ok = await_in_flight(Semaphore, 0).

%% An uncapped route has no semaphore process at all, so adding this
%% primitive costs a deployment that never opted in nothing.
an_unlimited_route_has_no_semaphore() ->
    Route = route(?UNCAPPED_ROUTE),
    ?assertEqual(unlimited, lachesis_in_flight_sup:ensure(?UNCAPPED_ROUTE)),
    ?assertEqual(not_found, lachesis_in_flight_sup:find(?UNCAPPED_ROUTE)),
    ok = lachesis_fake_backend:script([]),
    ?assertMatch({ok, _}, lachesis:chat(Route, messages(), retry_opts(0))),
    ?assertEqual(not_found, lachesis_in_flight_sup:find(?UNCAPPED_ROUTE)).

a_route_without_an_override_takes_the_default() ->
    Semaphore = lachesis_in_flight_sup:ensure(?DEFAULT_CAP_ROUTE),
    ?assertEqual(
        #{max_in_flight => 2, in_flight => 0},
        lachesis_in_flight:info(Semaphore)),
    First = hold_slot(Semaphore),
    Second = hold_slot(Semaphore),
    ?assertEqual({error, overloaded}, acquire_elsewhere(Semaphore)),
    ok = release_slot(First),
    ok = await_in_flight(Semaphore, 1),
    ?assertMatch({ok, _}, acquire_elsewhere(Semaphore)),
    ok = release_slot(Second),
    ok = await_in_flight(Semaphore, 0).

%% -- Helpers -------------------------------------------------------------

route(Id) ->
    {ok, Route} = lachesis:route(#{
        id => Id,
        provider => fake,
        backend => lachesis_fake_backend,
        endpoint => <<>>,
        endpoint_id => default,
        credential_scope => in_flight_tests,
        model => <<"fake/model">>,
        capabilities => lachesis_fake_backend:capabilities()
    }),
    Route.

messages() ->
    [erl_llm:new_message(#{role => user, content => <<"hi">>})].

%% The retry path is not under test here, and a one millisecond base
%% and cap keep the core's backoff out of the runtime.
retry_opts(MaxRetries) ->
    #{max_retries => MaxRetries, backoff => #{base_ms => 1, max_ms => 1, jitter => 0}}.

model_breaker(Route) ->
    lachesis_circuit_breaker_sup:ensure(
        lachesis_route:id(Route), lachesis_route:model(Route), chat).

in_flight(Semaphore) ->
    maps:get(in_flight, lachesis_in_flight:info(Semaphore)).

%% A slot belongs to the process that took it, so filling capacity
%% means holding it from somewhere other than the test process. The
%% handshake makes the hold a fact before the assertions run.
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

%% Acquiring from the test process would make the test itself a holder
%% for the rest of the case.
acquire_elsewhere(Semaphore) ->
    Test = self(),
    Pid = spawn(fun() ->
        Test ! {acquired, self(), lachesis_in_flight:acquire(Semaphore)}
    end),
    receive {acquired, Pid, Result} -> Result end.

%% Release is a cast and a reclaim is a monitor message, so neither is
%% ordered against a read from this process. Yield until the count
%% settles rather than giving it a deadline.
await_in_flight(Semaphore, Expected) ->
    case in_flight(Semaphore) of
        Expected ->
            ok;
        _Other ->
            erlang:yield(),
            await_in_flight(Semaphore, Expected)
    end.

%% A failure is recorded by cast, so the transition is not ordered
%% against the chat return.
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
