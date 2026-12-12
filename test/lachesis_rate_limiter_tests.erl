-module(lachesis_rate_limiter_tests).

-include_lib("eunit/include/eunit.hrl").

%% The bucket's own arithmetic, at the level the route suites cannot
%% reach: they configure a refill that deliberately cannot fire, and
%% they only ever take one token at a time.

%% A refill that cannot fire while a case runs keeps the wall clock out
%% of the assertions. The refill cases below deliver the timer's own
%% message by hand instead, so what they pin is what the handler does
%% rather than how promptly the timer arrives.
-define(NO_REFILL, 3600000).

rate_limiter_test_() ->
    [?_test(a_refill_restores_the_ceiling()),
     ?_test(a_refill_never_exceeds_the_ceiling()),
     ?_test(a_multi_token_acquire_spends_what_it_asks_for()),
     ?_test(a_refused_multi_token_acquire_spends_nothing())].

a_refill_restores_the_ceiling() ->
    Pid = limiter(2),
    ?assertEqual(ok, lachesis_rate_limiter:acquire(Pid)),
    ?assertEqual(ok, lachesis_rate_limiter:acquire(Pid)),
    ?assertEqual({error, rate_limited}, lachesis_rate_limiter:acquire(Pid)),
    ok = refill(Pid),
    ?assertEqual(2, lachesis_rate_limiter:available(Pid)),
    ?assertEqual(ok, lachesis_rate_limiter:acquire(Pid)),
    stop(Pid).

%% The bucket is refilled TO the ceiling, not BY it, so an idle window
%% cannot bank credit for a later burst.
a_refill_never_exceeds_the_ceiling() ->
    Pid = limiter(3),
    ok = refill(Pid),
    ok = refill(Pid),
    ?assertEqual(3, lachesis_rate_limiter:available(Pid)),
    ?assertEqual(ok, lachesis_rate_limiter:acquire(Pid)),
    ok = refill(Pid),
    ?assertEqual(3, lachesis_rate_limiter:available(Pid)),
    stop(Pid).

a_multi_token_acquire_spends_what_it_asks_for() ->
    Pid = limiter(5),
    ?assertEqual(ok, lachesis_rate_limiter:acquire(Pid, 3)),
    ?assertEqual(2, lachesis_rate_limiter:available(Pid)),
    stop(Pid).

%% A refusal is all or nothing: a request for more than the bucket holds
%% must not drain it part of the way, which would leave the remainder
%% spent on a request that never ran.
a_refused_multi_token_acquire_spends_nothing() ->
    Pid = limiter(5),
    ?assertEqual(ok, lachesis_rate_limiter:acquire(Pid, 3)),
    ?assertEqual({error, rate_limited}, lachesis_rate_limiter:acquire(Pid, 3)),
    ?assertEqual(2, lachesis_rate_limiter:available(Pid)),
    ?assertEqual(ok, lachesis_rate_limiter:acquire(Pid, 2)),
    ?assertEqual(0, lachesis_rate_limiter:available(Pid)),
    stop(Pid).

%% -- Helpers -------------------------------------------------------------

limiter(MaxTokens) ->
    {ok, Pid} = lachesis_rate_limiter:start_link(
        #{max_tokens => MaxTokens, refill_interval => ?NO_REFILL}),
    Pid.

%% A gen_server handles its mailbox in order and message order between
%% one sender and one receiver is guaranteed, so the read that follows
%% this sees the refill already applied.
refill(Pid) ->
    Pid ! refill,
    ok.

stop(Pid) ->
    ok = gen_server:stop(Pid).
