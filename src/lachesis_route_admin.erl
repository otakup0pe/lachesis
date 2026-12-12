-module(lachesis_route_admin).
%% @private

%% @doc Operator control over a route's live resilience primitives.
%%
%% A route's token bucket, in-flight semaphore and circuit breakers are
%% processes built on first use, and each reads configuration only when
%% it is built. {@link reset/1} drops them so the next request rebuilds
%% from current configuration; {@link reconfigure/2} changes the running
%% processes in place, keeping what they have already accounted for.

-export([reset/1, reconfigure/2, state/1]).

%% Route identity -- provider, endpoint and credential scope -- is what
%% the limiter and the breakers are keyed on, because together they
%% name one real upstream failure domain. Repointing a live route would
%% carry a tripped breaker and a half-spent bucket over to a different
%% upstream and make those keys a lie, so identity is refused here. A
%% caller that wants a different upstream builds a different route.
-define(IMMUTABLE_FIELDS, [
    id, provider, backend, endpoint, endpoint_id, credential_scope,
    model, capabilities
]).

-spec reset(atom()) -> ok.
reset(RouteId) when is_atom(RouteId) ->
    ok = lachesis_rate_limiter_sup:reset(RouteId),
    ok = lachesis_in_flight_sup:reset(RouteId),
    lachesis_circuit_breaker_sup:reset(RouteId).

-spec reconfigure(atom(), map()) ->
    ok | {error, lachesis:route_config_error()}.
reconfigure(RouteId, Opts) when is_atom(RouteId), is_map(Opts) ->
    case validate(maps:to_list(Opts)) of
        ok -> apply_sections(RouteId, Opts);
        {error, _} = Error -> Error
    end.

-spec state(atom()) -> lachesis:route_state().
state(RouteId) when is_atom(RouteId) ->
    #{
        route => RouteId,
        rate_limiter => limiter_state(RouteId),
        in_flight => in_flight_state(RouteId),
        route_breaker => route_breaker_state(RouteId),
        model_breakers => model_breaker_states(RouteId)
    }.

%% -- Reading -------------------------------------------------------------

%% A read never forces a primitive into existence: `undefined' means
%% this route has not built one yet, which is itself worth knowing.
limiter_state(RouteId) ->
    case lachesis_rate_limiter_sup:find(RouteId) of
        {ok, Pid} -> lachesis_rate_limiter:info(Pid);
        not_found -> undefined
    end.

in_flight_state(RouteId) ->
    case lachesis_in_flight_sup:find(RouteId) of
        {ok, Pid} -> lachesis_in_flight:info(Pid);
        not_found -> undefined
    end.

route_breaker_state(RouteId) ->
    case lachesis_circuit_breaker_sup:find_route(RouteId) of
        {ok, Pid} -> lachesis_circuit_breaker:info(Pid);
        not_found -> undefined
    end.

model_breaker_states(RouteId) ->
    [lachesis_circuit_breaker:info(Pid)
     || {_Model, _Op, Pid}
            <- lachesis_circuit_breaker_sup:model_breakers(RouteId)].

%% -- Validation ----------------------------------------------------------

validate([]) ->
    ok;
validate([{Section, Value} | Rest]) ->
    case validate_section(Section, Value) of
        ok -> validate(Rest);
        {error, _} = Error -> Error
    end.

validate_section(Section, Value) ->
    case lists:member(Section, ?IMMUTABLE_FIELDS) of
        true -> {error, {immutable_route_field, Section}};
        false -> validate_known(Section, Value)
    end.

validate_known(rate_limiter, Value) ->
    validate_opts(rate_limiter, Value);
validate_known(in_flight, Value) ->
    validate_opts(in_flight, Value);
validate_known(route_breaker, Value) ->
    validate_opts(route_breaker, Value);
validate_known(model_breakers, Value) ->
    validate_opts(model_breakers, Value);
validate_known(Section, _Value) ->
    {error, {unknown_route_option, Section}}.

validate_opts(Section, Value) when is_map(Value) ->
    validate_keys(Section, section_spec(Section), maps:to_list(Value));
validate_opts(Section, Value) ->
    {error, {invalid_route_option, Section, Value}}.

validate_keys(_Section, _Spec, []) ->
    ok;
validate_keys(Section, Spec, [{Key, Value} | Rest]) ->
    case lists:keyfind(Key, 1, Spec) of
        {Key, Predicate} ->
            case Predicate(Value) of
                true -> validate_keys(Section, Spec, Rest);
                false -> {error, {invalid_route_option, {Section, Key}, Value}}
            end;
        false ->
            {error, {unknown_route_option, {Section, Key}}}
    end.

section_spec(rate_limiter) ->
    [{max_tokens, fun pos_integer/1}, {refill_interval, fun pos_integer/1}];
section_spec(in_flight) ->
    [{max_in_flight, fun max_in_flight/1}];
section_spec(route_breaker) ->
    breaker_spec();
section_spec(model_breakers) ->
    breaker_spec().

breaker_spec() ->
    [{failure_threshold, fun pos_integer/1},
     {failure_ratio, fun ratio/1},
     {min_attempts, fun pos_integer/1},
     {window_max_ms, fun pos_integer/1},
     {window_max_size, fun pos_integer/1},
     {reset_timeout, fun pos_integer/1}].

pos_integer(Value) ->
    is_integer(Value) andalso Value > 0.

max_in_flight(unlimited) ->
    true;
max_in_flight(Value) ->
    pos_integer(Value).

ratio(Value) when is_float(Value) ->
    Value >= 0.0 andalso Value =< 1.0;
ratio(Value) when is_integer(Value) ->
    Value >= 0 andalso Value =< 1;
ratio(_Value) ->
    false.

%% -- Applying ------------------------------------------------------------

apply_sections(RouteId, Opts) ->
    ok = apply_rate_limiter(RouteId, maps:get(rate_limiter, Opts, #{})),
    ok = apply_in_flight(RouteId, maps:get(in_flight, Opts, #{})),
    ok = apply_route_breaker(RouteId, maps:get(route_breaker, Opts, #{})),
    apply_model_breakers(RouteId, maps:get(model_breakers, Opts, #{})).

apply_rate_limiter(_RouteId, Empty) when map_size(Empty) =:= 0 ->
    ok;
apply_rate_limiter(RouteId, Opts) ->
    lachesis_rate_limiter:set_opts(
        lachesis_rate_limiter_sup:ensure(RouteId), Opts).

apply_in_flight(_RouteId, Empty) when map_size(Empty) =:= 0 ->
    ok;
apply_in_flight(RouteId, #{max_in_flight := Max}) ->
    lachesis_in_flight_sup:set_max_in_flight(RouteId, Max).

apply_route_breaker(_RouteId, Empty) when map_size(Empty) =:= 0 ->
    ok;
apply_route_breaker(RouteId, Opts) ->
    lachesis_circuit_breaker:set_opts(
        lachesis_circuit_breaker_sup:ensure_route(RouteId), Opts).

%% Only the model breakers this route has already built can be changed:
%% the rest are keyed by model and operation, which are not known until
%% a request names them.
apply_model_breakers(_RouteId, Empty) when map_size(Empty) =:= 0 ->
    ok;
apply_model_breakers(RouteId, Opts) ->
    lists:foreach(
        fun({_Model, _Op, Pid}) ->
            ok = lachesis_circuit_breaker:set_opts(Pid, Opts)
        end,
        lachesis_circuit_breaker_sup:model_breakers(RouteId)).
