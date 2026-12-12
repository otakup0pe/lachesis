-module(lachesis_envelope_tests).

-include_lib("eunit/include/eunit.hrl").

retry_delay_starts_at_attempt_zero_test() ->
    Policy = #{max_retries => 3,
               backoff => #{base_ms => 10, max_ms => 40, jitter => 0}},
    Timeout = erl_llm:new_error(#{type => timeout, message => <<"timeout">>}),
    RateLimit = erl_llm:new_error(#{
        type => rate_limited,
        message => <<"rate limit">>,
        metadata => #{retry_after_ms => 25}
    }),
    ?assertEqual(10, lachesis_backoff:delay(Policy, Timeout, 0)),
    ?assertEqual(20, lachesis_backoff:delay(Policy, Timeout, 1)),
    ?assertEqual(25, lachesis_backoff:delay(Policy, RateLimit, 1)),
    ?assertEqual(40, lachesis_backoff:delay(Policy, RateLimit, 2)).

%% The envelope is verb-agnostic, so these drive it directly with
%% operations that are not chat. Route ids are per-test on purpose:
%% limiters and breakers are processes keyed by route id in a registry
%% that lives as long as the application, so a shared id would carry a
%% drained bucket or a tripped breaker from one test into the next.
-define(LIMITED_ROUTE, envelope_limited_route).
-define(ACCOUNT_ROUTE, envelope_account_route).
-define(STREAM_ROUTE, envelope_stream_route).
-define(RETRIED_ROUTE, envelope_retried_route).
-define(DEFERRED_ROUTE, envelope_deferred_route).
-define(CAPABILITY_ROUTE, envelope_capability_route).

%% A refill or a reset that cannot fire during the suite removes the
%% wall clock from the assertions: the bucket and the breaker only move
%% when a request moves them.
-define(NO_REFILL, 3600000).
-define(NO_RESET, 3600000).

envelope_test_() ->
    {setup,
     fun setup/0,
     fun teardown/1,
     fun(_) -> [
         ?_test(limiter_refuses_a_non_chat_verb()),
         ?_test(an_account_scoped_verb_uses_the_route_breaker()),
         ?_test(streaming_takes_a_token_and_is_never_retried()),
         ?_test(a_retrying_verb_takes_a_token_per_attempt()),
         ?_test(a_deferred_outcome_is_recorded_by_its_recorder()),
         ?_test(capability_admission_is_per_operation()),
         ?_test(request_stop_identifies_the_routed_model())
     ] end}.

%% Only the keys under test are set; the rest stay on the shipped
%% defaults. Everything is scoped per_route because one application env
%% serves every route in the suite.
%%
%% The route breaker is a RATIO breaker -- route_opts/1 strips
%% failure_threshold -- so an account-scoped route is tripped by
%% min_attempts at failure_ratio 1.0 rather than by a count.
setup() ->
    application:set_env(
        lachesis, rate_limiter_opts,
        #{per_route => #{
            ?LIMITED_ROUTE =>
                #{max_tokens => 1, refill_interval => ?NO_REFILL},
            ?STREAM_ROUTE =>
                #{max_tokens => 2, refill_interval => ?NO_REFILL},
            ?RETRIED_ROUTE =>
                #{max_tokens => 2, refill_interval => ?NO_REFILL}}}),
    application:set_env(
        lachesis, circuit_breaker_opts,
        #{per_route => #{
            ?ACCOUNT_ROUTE => #{
                failure_ratio => 1.0,
                min_attempts => 2,
                window_max_ms => ?NO_RESET,
                reset_timeout => ?NO_RESET}}}),
    {ok, Apps} = application:ensure_all_started(lachesis),
    Apps.

teardown(Apps) ->
    lists:foreach(fun application:stop/1, lists:reverse(Apps)),
    application:unset_env(lachesis, rate_limiter_opts),
    application:unset_env(lachesis, circuit_breaker_opts).

%% The bucket holds one token, so the second embeddings call is
%% refused before the operation's attempt runs at all.
limiter_refuses_a_non_chat_verb() ->
    Route = route(?LIMITED_ROUTE, [embeddings]),
    {Attempt, Calls} = scripted([ok]),
    Operation = (embeddings_operation(0))#{attempt => Attempt},
    ?assertMatch({ok, _}, lachesis:invoke(Route, Operation)),
    ?assertEqual(1, Calls()),
    {error, Error} = lachesis:invoke(Route, Operation),
    ?assertEqual(rate_limited, erl_llm:error_type(Error)),
    Metadata = erl_llm:error_metadata(Error),
    ?assertEqual(local, maps:get(source, Metadata)),
    ?assertEqual(embeddings, maps:get(operation, Metadata)),
    ?assertEqual(1, Calls()).

%% models/credits/key_info are account facts, not model calls. Their
%% failures belong to the ROUTE breaker, and no model breaker should
%% come into existence to hold them.
an_account_scoped_verb_uses_the_route_breaker() ->
    Route = route(?ACCOUNT_ROUTE, []),
    {Attempt, Calls} = scripted([{error, timeout}]),
    Operation = (account_operation())#{attempt => Attempt},
    {error, First} = lachesis:invoke(Route, Operation),
    ?assertEqual(timeout, erl_llm:error_type(First)),

    %% No model breaker came into existence to hold it.
    ?assertEqual([], lachesis_circuit_breaker_sup:model_breakers(?ACCOUNT_ROUTE)),
    Breaker = lachesis_circuit_breaker_sup:ensure_route(?ACCOUNT_ROUTE),

    %% One attempt, counted ONCE. An account-scoped operation resolves
    %% to the route breaker on both axes, so recording it per axis
    %% would put two entries in the window and trip it here at
    %% min_attempts 2 rather than on the next attempt.
    ?assertEqual(1, window_size(Breaker)),
    ?assertEqual(closed, lachesis_circuit_breaker:state(Breaker)),

    {error, Second} = lachesis:invoke(Route, Operation),
    ?assertEqual(timeout, erl_llm:error_type(Second)),
    ?assertEqual(2, Calls()),
    ?assertEqual(open, lachesis_circuit_breaker:state(Breaker)),

    {error, Refused} = lachesis:invoke(Route, Operation),
    ?assertEqual(circuit_open, erl_llm:error_type(Refused)),
    ?assertEqual(2, Calls()).

%% A stream is handed to its caller the moment it starts, so replaying
%% it would deliver a second event sequence against a reference the
%% caller already holds. It still spends a token, because the attempt
%% it did make reached the upstream.
streaming_takes_a_token_and_is_never_retried() ->
    Route = route(?STREAM_ROUTE, [chat, streaming]),
    Limiter = lachesis_rate_limiter_sup:ensure(?STREAM_ROUTE),
    ?assertEqual(2, lachesis_rate_limiter:available(Limiter)),
    {Attempt, Calls} = scripted([{error, timeout}]),
    Operation = (stream_operation())#{attempt => Attempt},
    {error, Error} = lachesis:invoke(Route, Operation),
    ?assertEqual(timeout, erl_llm:error_type(Error)),
    ?assertEqual(1, Calls()),
    ?assertEqual(1, lachesis_rate_limiter:available(Limiter)).

%% The same retryable error, on an operation that declares a budget:
%% the difference is the policy, not the error.
a_retrying_verb_takes_a_token_per_attempt() ->
    Route = route(?RETRIED_ROUTE, [embeddings]),
    Limiter = lachesis_rate_limiter_sup:ensure(?RETRIED_ROUTE),
    ?assertEqual(2, lachesis_rate_limiter:available(Limiter)),
    {Attempt, Calls} = scripted([{error, timeout}]),
    Operation = (embeddings_operation(1))#{attempt => Attempt},
    {error, Error} = lachesis:invoke(Route, Operation),
    ?assertEqual(timeout, erl_llm:error_type(Error)),
    ?assertEqual(2, Calls()),
    ?assertEqual(0, lachesis_rate_limiter:available(Limiter)).

%% `record => deferred' means the envelope leaves the breakers alone:
%% the operation's health is not known when its attempt returns.
a_deferred_outcome_is_recorded_by_its_recorder() ->
    Route = route(?DEFERRED_ROUTE, [chat, streaming]),
    Scope = #{name => chat_stream, breaker => model},
    Recorder = lachesis:outcome_recorder(Route, Scope),
    ModelBreaker = lachesis_circuit_breaker_sup:ensure(
        ?DEFERRED_ROUTE, model(), chat_stream),
    RouteBreaker = lachesis_circuit_breaker_sup:ensure_route(?DEFERRED_ROUTE),
    {Attempt, Calls} = scripted([ok]),
    Operation = (stream_operation())#{attempt => Attempt},
    ?assertMatch({ok, _}, lachesis:invoke(Route, Operation)),
    ?assertEqual(1, Calls()),
    ?assertEqual(0, window_size(ModelBreaker)),
    ?assertEqual(0, window_size(RouteBreaker)),

    ok = lachesis:record_outcome(Recorder, failure),
    ?assertEqual(1, window_size(ModelBreaker)),
    ?assertEqual(1, window_size(RouteBreaker)).

%% Admission asks for what THIS operation needs, not for chat.
capability_admission_is_per_operation() ->
    Route = route(?CAPABILITY_ROUTE, [chat]),
    {Attempt, Calls} = scripted([ok]),
    Operation = (embeddings_operation(0))#{attempt => Attempt},
    {error, Error} = lachesis:invoke(Route, Operation),
    ?assertEqual(unsupported_capability, erl_llm:error_type(Error)),
    ?assertEqual(
        embeddings, maps:get(capability, erl_llm:error_metadata(Error))),
    ?assertEqual(0, Calls()).

request_stop_identifies_the_routed_model() ->
    {ok, _} = application:ensure_all_started(telemetry),
    Ref = make_ref(),
    ok = telemetry:attach(
        Ref, [lachesis, request, stop],
        fun(_Event, _Measurements, Metadata, {Owner, Tag}) ->
            Owner ! {Tag, Metadata}
        end,
        {self(), Ref}),
    Id = envelope_telemetry_route,
    Model = model(),
    Route = route(Id, [embeddings]),
    {Attempt, _Calls} = scripted([ok]),
    try
        ?assertMatch({ok, _}, lachesis:invoke(
            Route, (embeddings_operation(0))#{attempt => Attempt})),
        Metadata = receive {Ref, Data} -> Data after 0 -> missing end,
        ?assertMatch(#{provider := fake, route := Id, model := Model,
                       operation := embeddings, status := ok}, Metadata)
    after
        ok = telemetry:detach(Ref)
    end.

%% -- Fixtures --------------------------------------------------------

model() -> <<"fake/model">>.

route(Id, Capabilities) ->
    {ok, Route} = lachesis:route(#{
        id => Id,
        provider => fake,
        backend => lachesis_fake_backend,
        endpoint => <<>>,
        endpoint_id => default,
        credential_scope => envelope_tests,
        model => model(),
        capabilities => Capabilities
    }),
    Route.

%% The retry path is under test, the sleep is not: a one millisecond
%% base and cap keep the core's backoff out of the runtime.
embeddings_operation(MaxRetries) ->
    #{
        name => embeddings,
        capabilities => [embeddings],
        breaker => model,
        retry => #{max_retries => MaxRetries, backoff => #{base_ms => 1, max_ms => 1, jitter => 0}},
        conformance => outcome,
        record => outcome
    }.

account_operation() ->
    #{
        name => models,
        capabilities => [],
        breaker => route,
        retry => #{max_retries => 0, backoff => #{base_ms => 1, max_ms => 1, jitter => 0}},
        conformance => outcome,
        record => outcome
    }.

stream_operation() ->
    #{
        name => chat_stream,
        capabilities => [chat, streaming],
        breaker => model,
        retry => never,
        conformance => outcome,
        record => deferred
    }.

%% One attempt per entry; an exhausted script repeats its last entry,
%% so a test that asserts on the call count cannot pass by running out.
scripted(Outcomes) when is_list(Outcomes), Outcomes =/= [] ->
    Counter = counters:new(1, []),
    Attempt = fun() ->
        counters:add(Counter, 1, 1),
        N = counters:get(Counter, 1),
        outcome(lists:nth(min(N, length(Outcomes)), Outcomes))
    end,
    {Attempt, fun() -> counters:get(Counter, 1) end}.

outcome(ok) ->
    {ok, #{payload => <<"provider-shaped">>}};
outcome({error, Type}) when is_atom(Type) ->
    {error, erl_llm:new_error(#{
        type => Type,
        message => <<"scripted failure">>,
        metadata => #{source => remote, provider => fake}
    })}.

window_size(Breaker) ->
    maps:get(window_size, lachesis_circuit_breaker:info(Breaker)).
