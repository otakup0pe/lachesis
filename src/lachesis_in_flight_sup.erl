-module(lachesis_in_flight_sup).
-behaviour(supervisor).

-export([start_link/0, ensure/1, find/1, reset/1, set_max_in_flight/2]).
-export([route_opts/1, max_in_flight/1]).
-export([init/1]).

-define(TAB, lachesis_in_flight_registry).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    _ = ets:new(?TAB, [named_table, public, set, {read_concurrency, true}]),
    SupFlags = #{strategy => simple_one_for_one, intensity => 10, period => 60},
    ChildSpec = #{
        id => lachesis_in_flight,
        start => {lachesis_in_flight, start_link, []},
        restart => temporary,
        type => worker
    },
    {ok, {SupFlags, [ChildSpec]}}.

%% A route with no configured cap has no semaphore process at all:
%% `unlimited' is the answer rather than a process that always says
%% yes. Capacity is opt-in, so configuring nothing bounds nothing.
-spec ensure(atom()) -> pid() | unlimited.
ensure(RouteId) when is_atom(RouteId) ->
    case lookup(RouteId) of
        {ok, Pid} -> Pid;
        not_found -> ensure_capped(RouteId, max_in_flight(route_opts(RouteId)))
    end.

ensure_capped(_RouteId, unlimited) ->
    unlimited;
ensure_capped(RouteId, Max) when is_integer(Max) ->
    start_semaphore(RouteId, Max).

%% Read-only: reports what exists rather than building it.
-spec find(atom()) -> {ok, pid()} | not_found.
find(RouteId) when is_atom(RouteId) ->
    lookup(RouteId).

-spec reset(atom()) -> ok.
reset(RouteId) when is_atom(RouteId) ->
    case lookup(RouteId) of
        {ok, Pid} ->
            true = ets:delete(?TAB, RouteId),
            terminate(Pid);
        not_found ->
            ok
    end.

%% Capping a route that was running uncapped has to build the
%% semaphore, because an uncapped route does not have one.
-spec set_max_in_flight(atom(), lachesis_in_flight:max()) -> ok.
set_max_in_flight(RouteId, unlimited) when is_atom(RouteId) ->
    case lookup(RouteId) of
        {ok, Pid} -> lachesis_in_flight:set_max_in_flight(Pid, unlimited);
        not_found -> ok
    end;
set_max_in_flight(RouteId, Max)
  when is_atom(RouteId), is_integer(Max), Max > 0 ->
    case lookup(RouteId) of
        {ok, Pid} ->
            lachesis_in_flight:set_max_in_flight(Pid, Max);
        not_found ->
            _ = start_semaphore(RouteId, Max),
            ok
    end.

-spec route_opts(atom()) -> map().
route_opts(RouteId) ->
    Defaults = lachesis_defaults:in_flight_opts(),
    All = application:get_env(lachesis, in_flight_opts, Defaults),
    Default = maps:merge(Defaults, maps:without([per_route], All)),
    PerRoute = maps:get(per_route, All, #{}),
    maps:merge(Default, maps:get(RouteId, PerRoute, #{})).

-spec max_in_flight(map()) -> lachesis_in_flight:max().
max_in_flight(Opts) ->
    maps:get(max_in_flight, Opts, unlimited).

lookup(RouteId) ->
    case ets:lookup(?TAB, RouteId) of
        [{RouteId, Pid}] when is_pid(Pid) ->
            case is_process_alive(Pid) of
                true -> {ok, Pid};
                false ->
                    ets:delete(?TAB, RouteId),
                    not_found
            end;
        [] ->
            not_found
    end.

start_semaphore(RouteId, Max) ->
    case supervisor:start_child(?MODULE, [#{max_in_flight => Max}]) of
        {ok, Pid} ->
            register_semaphore(RouteId, Pid, Max);
        {error, Reason} ->
            error({in_flight_start_failed, RouteId, Reason})
    end.

register_semaphore(RouteId, Pid, Max) ->
    case ets:insert_new(?TAB, {RouteId, Pid}) of
        true ->
            Pid;
        false ->
            ok = supervisor:terminate_child(?MODULE, Pid),
            case lookup(RouteId) of
                {ok, Existing} -> Existing;
                not_found -> start_semaphore(RouteId, Max)
            end
    end.

terminate(Pid) ->
    case supervisor:terminate_child(?MODULE, Pid) of
        ok -> ok;
        {error, not_found} -> ok
    end.
