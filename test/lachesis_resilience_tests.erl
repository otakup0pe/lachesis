-module(lachesis_resilience_tests).

-include_lib("eunit/include/eunit.hrl").

route_failure_domains_test_() ->
    {setup,
     fun setup/0,
     fun teardown/1,
     fun(_) -> [
         ?_test(limiters_are_route_scoped()),
         ?_test(breakers_are_route_scoped()),
         ?_test(held_open_requires_explicit_release())
     ] end}.

setup() ->
    application:set_env(lachesis, rate_limiter_opts,
                        #{max_tokens => 1, refill_interval => 60000}),
    application:set_env(lachesis, circuit_breaker_opts,
                        #{failure_threshold => 1,
                          reset_timeout => 60000}),
    {ok, Apps} = application:ensure_all_started(lachesis),
    Apps.

teardown(Apps) ->
    lists:foreach(fun application:stop/1, lists:reverse(Apps)),
    application:unset_env(lachesis, rate_limiter_opts),
    application:unset_env(lachesis, circuit_breaker_opts).

limiters_are_route_scoped() ->
    A = lachesis_rate_limiter_sup:ensure(anthropic),
    B = lachesis_rate_limiter_sup:ensure(openrouter),
    ?assertEqual(ok, lachesis_rate_limiter:acquire(A)),
    ?assertEqual({error, rate_limited}, lachesis_rate_limiter:acquire(A)),
    ?assertEqual(ok, lachesis_rate_limiter:acquire(B)).

breakers_are_route_scoped() ->
    A = lachesis_circuit_breaker_sup:ensure(anthropic, <<"claude">>, chat),
    B = lachesis_circuit_breaker_sup:ensure(openrouter, <<"gpt">>, chat),
    lachesis_circuit_breaker:record_failure(A),
    ok = await_state(A, open),
    ?assertEqual({error, circuit_open}, lachesis_circuit_breaker:allow(A)),
    ?assertEqual(ok, lachesis_circuit_breaker:allow(B)).

held_open_requires_explicit_release() ->
    A = lachesis_circuit_breaker_sup:ensure_route(anthropic),
    B = lachesis_circuit_breaker_sup:ensure_route(openrouter),
    ok = lachesis_circuit_breaker:hold_open(A, spend_limit),
    ?assertEqual(
        {error, {circuit_held, spend_limit}},
        lachesis_circuit_breaker:allow(A)),
    ?assertEqual(ok, lachesis_circuit_breaker:allow(B)),
    ok = lachesis_circuit_breaker:release(A),
    ?assertEqual(ok, lachesis_circuit_breaker:allow(A)).

await_state(Breaker, Expected) ->
    case lachesis_circuit_breaker:state(Breaker) of
        Expected -> ok;
        _Other ->
            erlang:yield(),
            await_state(Breaker, Expected)
    end.
