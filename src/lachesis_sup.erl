-module(lachesis_sup).
-behaviour(supervisor).

-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    Children = [
        #{id => lachesis_backend_registry,
          start => {lachesis_backend_registry, start_link, []},
          type => worker},
        #{id => lachesis_rate_limiter_sup,
          start => {lachesis_rate_limiter_sup, start_link, []},
          type => supervisor},
        #{id => lachesis_in_flight_sup,
          start => {lachesis_in_flight_sup, start_link, []},
          type => supervisor},
        #{id => lachesis_circuit_breaker_sup,
          start => {lachesis_circuit_breaker_sup, start_link, []},
          type => supervisor}
    ],
    {ok, {#{strategy => one_for_one, intensity => 5, period => 10}, Children}}.
