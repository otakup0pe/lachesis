-module(lachesis_defaults).

-export([
    rate_limiter_opts/0,
    in_flight_opts/0,
    circuit_breaker_opts/0,
    route_circuit_breaker_opts/0
]).

-spec rate_limiter_opts() ->
    #{max_tokens := 60, refill_interval := 60000}.
rate_limiter_opts() ->
    #{max_tokens => 60, refill_interval => 60000}.

%% Concurrency is capped only where an operator asked for it. An
%% unconfigured route runs uncapped, so adding this primitive cannot
%% quietly throttle a deployment that never opted in.
-spec in_flight_opts() -> #{max_in_flight := unlimited}.
in_flight_opts() ->
    #{max_in_flight => unlimited}.

-spec circuit_breaker_opts() ->
    #{failure_threshold := 5, reset_timeout := 30000}.
circuit_breaker_opts() ->
    #{failure_threshold => 5, reset_timeout => 30000}.

-spec route_circuit_breaker_opts() ->
    #{failure_ratio := float(), window_max_ms := 600000,
      min_attempts := 10, reset_timeout := 120000}.
route_circuit_breaker_opts() ->
    #{
        failure_ratio => 0.8,
        window_max_ms => 600000,
        min_attempts => 10,
        reset_timeout => 120000
    }.
