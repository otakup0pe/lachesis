-module(lachesis_envelope).
-moduledoc false.

%% Core-owned resilience envelope, shared by every verb.
%%
%% An operation supplies exactly ONE upstream attempt and declares its
%% own policy; the envelope owns capability admission, circuit breaking,
%% the in-flight semaphore, rate limiting, retry, hold-open, result
%% conformance and the request span. A provider therefore cannot run a
%% second retry loop against the same upstream, whatever the verb.
%%
%% Route-scoped state -- the limiter, the semaphore, the breakers and
%% the hold-open latch, all keyed by route identity -- is reached only
%% from here. Retry budgets come from lachesis_retry; the
%% neutral retry classification and backoff come from erl_llm.

-export([run/2, recorder/2, record_outcome/2]).
-export_type([operation/0, result/0, recorder/0, breaker_scope/0,
              conformance/0, recording/0, scope/0]).

%% The ok payload is whatever the verb produces; the error branch must
%% be a core error, because that is what the envelope classifies.
-type result() :: {ok, term()} | {error, erl_llm:error()}.

%% A model-scoped verb keys its breaker on the route's model. An
%% account-scoped one -- listing models, reading a key, reading a
%% balance -- has no model to key on, so its failures belong to the
%% ROUTE breaker.
-type breaker_scope() :: model | route.

%% `response' additionally requires the ok payload to be a conforming
%% `erl_llm:response()'. `outcome' accepts any ok payload and still
%% checks the error branch.
-type conformance() :: response | embedding_response | outcome.

%% `deferred' is for an operation whose attempt reports only that the
%% work STARTED -- a stream already handed to its caller. The envelope
%% admits it and records nothing, because the health signal arrives
%% after the call returns; the operation reports it later with
%% record_outcome/2.
-type recording() :: outcome | deferred.

-type operation() :: #{
    name := atom(),
    capabilities := [erl_llm_backend:capability()],
    breaker := breaker_scope(),
    retry := lachesis_retry:policy(),
    conformance := conformance(),
    record := recording(),
    attempt := fun(() -> result())
}.

-type recorder() :: lachesis:outcome_recorder().

%% The two fields that decide which breakers an operation answers to.
%% An `operation()' satisfies it, which is the point: a deferred
%% outcome has to land on the breakers its admission came from.
-type scope() :: #{name := atom(), breaker := breaker_scope(), _ => _}.

-type ctx() :: #{
    route_id := lachesis:route_id(),
    provider := atom(),
    operation := atom(),
    limiter := pid(),
    semaphore := pid() | unlimited,
    breakers := [pid()],
    route_breaker := pid()
}.

-spec run(lachesis_route:route(), operation()) -> result().
run(Route, Operation) when is_map(Operation) ->
    Meta = #{
        provider => lachesis_route:provider(Route),
        route => lachesis_route:id(Route),
        model => breaker_model(maps:get(breaker, Operation), Route),
        operation => maps:get(name, Operation)
    },
    lachesis_telemetry:span(
        [lachesis, request], Meta,
        fun() -> spanned(Route, Operation, Meta) end).

%% Issued against the same breakers run/2 admits and records
%% on, so a `deferred' operation reports to exactly the failure domains
%% its admission was taken from.
-spec recorder(lachesis_route:route(), scope()) -> recorder().
recorder(Route, Scope) when is_map(Scope) ->
    #{'$lachesis' => recorder, breakers => breakers(Route, Scope)}.

-spec record_outcome(recorder(), success | failure) -> ok.
record_outcome(#{'$lachesis' := recorder, breakers := Breakers}, Outcome) ->
    record_breakers(Breakers, Outcome).

%% The span covers admission as well as the attempts, so a request
%% refused by a breaker or the limiter is still one observable request.
spanned(Route, Operation, Meta) ->
    {Result, Attempts} = admitted(Route, Operation),
    StopMeta = maps:merge(
        Meta#{attempts => Attempts},
        result_meta(maps:get(conformance, Operation), Result)),
    {Result, StopMeta}.

admitted(Route, Operation) ->
    case unsupported(Route, maps:get(capabilities, Operation)) of
        none ->
            case lachesis_retry:validate(maps:get(retry, Operation)) of
                ok -> dispatch(Route, Operation);
                {error, Reason} -> {{error, retry_policy_error(Reason)}, 0}
            end;
        Capability ->
            {{error, capability_error(Route, Capability)}, 0}
    end.

retry_policy_error(Reason) ->
    erl_llm:new_error(#{
        type => invalid_request,
        message => <<"Invalid retry policy">>,
        metadata => #{source => local, reason => {invalid_retry_policy, Reason}}
    }).

capability_error(Route, Capability) ->
    erl_llm:new_error(#{
        type => unsupported_capability,
        message => <<"Route does not declare a required capability">>,
        metadata => #{
            source => local,
            provider => lachesis_route:provider(Route),
            route => lachesis_route:id(Route),
            capability => Capability
        }
    }).

dispatch(Route, Operation) ->
    Ctx = ctx(Route, Operation),
    case admit(Ctx) of
        {ok, Slot} ->
            try attempt(Ctx, Operation, 0, undefined)
            after
                lachesis_in_flight:release(Slot)
            end;
        {error, _} = Error ->
            {Error, 0}
    end.

ctx(Route, Operation) ->
    RouteId = lachesis_route:id(Route),
    #{
        route_id => RouteId,
        provider => lachesis_route:provider(Route),
        operation => maps:get(name, Operation),
        limiter => lachesis_rate_limiter_sup:ensure(RouteId),
        semaphore => lachesis_in_flight_sup:ensure(RouteId),
        breakers => breakers(Route, Operation),
        route_breaker => lachesis_circuit_breaker_sup:ensure_route(RouteId)
    }.

breakers(Route, Operation) ->
    RouteId = lachesis_route:id(Route),
    distinct(
        lachesis_circuit_breaker_sup:ensure(
            RouteId,
            breaker_model(maps:get(breaker, Operation), Route),
            maps:get(name, Operation)),
        lachesis_circuit_breaker_sup:ensure_route(RouteId)).

%% An account-scoped operation keys on the route breaker, which IS the
%% aggregate -- so the pair collapses to one process, and it has to be
%% admitted and recorded once rather than counted twice.
distinct(Breaker, Breaker) -> [Breaker];
distinct(OpBreaker, RouteBreaker) -> [OpBreaker, RouteBreaker].

breaker_model(model, Route) -> lachesis_route:model(Route);
breaker_model(route, _Route) -> undefined.

%% Breakers admit new WORK, once. A retry belongs to a request they
%% already admitted, so re-checking them would let the failure THIS
%% request just recorded refuse its own retry -- which silently voids
%% the retry budget on any route whose threshold is as low as its
%% retry count. The limiter is different and is taken per attempt,
%% because every attempt really does consume upstream quota.
%%
%% The order is load-bearing: breakers, then the in-flight slot, then
%% the limiter. An open circuit must not consume a slot, and capacity
%% is backpressure where the limiter is quota -- a route that is out of
%% slots has to say so before it spends a token saying it.
admit(Ctx) ->
    case allow_all(maps:get(breakers, Ctx), Ctx) of
        ok -> acquire_slot(maps:get(semaphore, Ctx), Ctx);
        {error, _} = Error -> Error
    end.

allow_all([], _Ctx) ->
    ok;
allow_all([Breaker | Rest], Ctx) ->
    case allow(Breaker, Ctx) of
        ok -> allow_all(Rest, Ctx);
        {error, _} = Error -> Error
    end.

allow(Breaker, Ctx) ->
    case lachesis_circuit_breaker:allow(Breaker) of
        ok ->
            ok;
        {error, circuit_open} ->
            {error, local_error(
                circuit_open,
                <<"Circuit breaker open -- upstream appears unhealthy">>,
                Ctx, #{})};
        {error, {circuit_held, Reason}} ->
            {error, local_error(
                circuit_open,
                <<"Route held open until its spend limit is restored">>,
                Ctx, #{held => true, held_reason => Reason})}
    end.

%% One slot per REQUEST, not per attempt: a slot stands for one request
%% held open against the upstream, and a retry is that same request
%% continuing. Releasing between attempts would let another request
%% take the slot mid-retry, and would let a whole backlog wake from
%% backoff together and walk straight past the cap. Holding it across
%% the backoff sleep is the conservative reading and is deliberate.
acquire_slot(unlimited, _Ctx) ->
    {ok, no_slot};
acquire_slot(Semaphore, Ctx) when is_pid(Semaphore) ->
    case lachesis_in_flight:acquire(Semaphore) of
        {ok, _Slot} = Acquired ->
            Acquired;
        {error, overloaded} ->
            event([lachesis, in_flight, rejected], Ctx),
            {error, local_error(
                overloaded,
                <<"Route is at its in-flight request cap">>,
                Ctx, #{})}
    end.

attempt(Ctx, Operation, Attempt, Previous) ->
    case acquire(maps:get(limiter, Ctx), Ctx) of
        ok ->
            Run = maps:get(attempt, Operation),
            classify(Run(), Ctx, Operation, Attempt);
        {error, _} = Throttled ->
            {throttled(Throttled, Previous), Attempt}
    end.

%% On a retry the upstream failure that caused it is the more useful
%% report than the local throttle that stopped us trying again.
throttled(Throttled, undefined) -> Throttled;
throttled(_Throttled, Previous) -> {error, Previous}.

acquire(Limiter, Ctx) ->
    case lachesis_rate_limiter:acquire(Limiter) of
        ok ->
            ok;
        {error, rate_limited} ->
            event([lachesis, rate_limiter, rejected], Ctx),
            {error, local_error(
                rate_limited, <<"Local rate limiter exhausted">>,
                Ctx, #{})}
    end.

%% A provider that returns a malformed term is misbehaving, which is a
%% breaker-worthy failure but never a retryable one.
classify(Result, Ctx, Operation, Attempt) ->
    case conforms(maps:get(conformance, Operation), Result) of
        ok ->
            conforming(Result, Ctx, Operation, Attempt);
        {error, Reason} ->
            record(failure, Ctx, Operation),
            {{error, local_error(
                invalid_provider_result,
                <<"Provider returned a malformed result">>,
                Ctx, #{reason => Reason})},
             Attempt + 1}
    end.

conforms(response, Result) -> erl_llm:validate_result(Result);
conforms(embedding_response, Result) ->
    erl_llm:validate_embedding_result(Result);
conforms(outcome, Result) -> erl_llm:validate_outcome(Result).

conforming({ok, _Payload} = Result, Ctx, Operation, Attempt) ->
    record(success, Ctx, Operation),
    {Result, Attempt + 1};
conforming({error, Error}, Ctx, Operation, Attempt) ->
    Type = erl_llm:error_type(Error),
    case holds_route_open(Type) of
        true ->
            ok = lachesis_circuit_breaker:hold_open(
                maps:get(route_breaker, Ctx), Type),
            {{error, Error}, Attempt + 1};
        false ->
            maybe_retry(Type, Error, Ctx, Operation, Attempt)
    end.

%% An enforced spend limit is durable: the route stays shut until a
%% human restores billing, which is why it is held rather than tripped.
holds_route_open(insufficient_credits) -> true;
holds_route_open(Type) when is_atom(Type) -> false.

maybe_retry(Type, Error, Ctx, Operation, Attempt) ->
    case erl_llm_retry:retryable(Error) of
        true ->
            record_retryable_failure(Type, Ctx, Operation),
            retry(maps:get(retry, Operation), Error, Ctx, Operation, Attempt);
        false ->
            {{error, Error}, Attempt + 1}
    end.

record_retryable_failure(Type, _Ctx, _Operation)
  when Type =:= overloaded; Type =:= rate_limited ->
    ok;
record_retryable_failure(_Type, Ctx, Operation) ->
    record(failure, Ctx, Operation).

retry(Policy, Error, Ctx, Operation, Attempt) ->
    case lachesis_retry:allows(Policy, Attempt) of
        true ->
            event([lachesis, request, retry], Ctx),
            timer:sleep(lachesis_backoff:delay(Policy, Error, Attempt)),
            attempt(Ctx, Operation, Attempt + 1, Error);
        false ->
            {{error, Error}, Attempt + 1}
    end.

record(Outcome, Ctx, Operation) ->
    record_declared(maps:get(record, Operation), Outcome, Ctx).

record_declared(deferred, _Outcome, _Ctx) ->
    ok;
record_declared(outcome, Outcome, Ctx) ->
    record_breakers(maps:get(breakers, Ctx), Outcome).

record_breakers(Breakers, success) ->
    lists:foreach(fun lachesis_circuit_breaker:record_success/1, Breakers);
record_breakers(Breakers, failure) ->
    lists:foreach(fun lachesis_circuit_breaker:record_failure/1, Breakers).

result_meta(Conformance, {ok, Payload}) ->
    (usage_meta(Conformance, Payload))#{status => ok};
result_meta(_Conformance, {error, Error}) ->
    #{status => error,
      error_type => erl_llm:error_type(Error),
      status_code => erl_llm:error_code(Error)}.

%% Only a conforming response carries usage the core can read; an
%% opaque payload belongs to the provider that produced it.
usage_meta(response, Response) ->
    usage_values(erl_llm:response_usage(Response));
usage_meta(embedding_response, Response) ->
    usage_values(erl_llm:embedding_response_usage(Response));
usage_meta(outcome, _Payload) ->
    #{}.

usage_values(Usage) ->
    #{
        input_tokens => erl_llm:usage_input_tokens(Usage),
        output_tokens => erl_llm:usage_output_tokens(Usage),
        total_tokens => erl_llm:usage_total_tokens(Usage)
    }.

unsupported(_Route, []) ->
    none;
unsupported(Route, [Capability | Rest]) ->
    case lachesis_route:supports(Route, Capability) of
        true -> unsupported(Route, Rest);
        false -> Capability
    end.

-spec local_error(atom(), binary(), ctx(), map()) -> erl_llm:error().
local_error(Type, Message, Ctx, Extra) ->
    erl_llm:new_error(#{
        type => Type,
        message => Message,
        metadata => maps:merge(
            #{
                source => local,
                provider => maps:get(provider, Ctx),
                route => maps:get(route_id, Ctx),
                operation => maps:get(operation, Ctx)
            },
            Extra)
    }).

%% Telemetry metadata stays bounded to configured atoms; model ids and
%% endpoints are deliberately absent from label space.
event(Name, Ctx) ->
    lachesis_telemetry:event(Name, #{}, #{
        provider => maps:get(provider, Ctx),
        route => maps:get(route_id, Ctx),
        operation => maps:get(operation, Ctx)
    }).
