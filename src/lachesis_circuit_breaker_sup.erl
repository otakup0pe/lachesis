-module(lachesis_circuit_breaker_sup).
-behaviour(supervisor).

-export([start_link/0, ensure/3, ensure_route/1]).
-export([find_route/1, model_breakers/1, reset/1]).
-export([breaker_opts/3, route_opts/1]).
-export([init/1]).

-define(TAB, lachesis_circuit_breaker_registry).
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    _ = ets:new(?TAB, [named_table, public, set, {read_concurrency, true}]),
    SupFlags = #{strategy => simple_one_for_one, intensity => 10, period => 60},
    ChildSpec = #{
        id => lachesis_circuit_breaker,
        start => {lachesis_circuit_breaker, start_link, []},
        restart => temporary,
        type => worker
    },
    {ok, {SupFlags, [ChildSpec]}}.

-spec ensure(atom(), binary() | undefined, atom() | undefined) ->
    pid() | undefined.
ensure(RouteId, Model, Op) when is_atom(RouteId), is_binary(Model) ->
    Key = {model, RouteId, Model, Op},
    Opts = breaker_opts(RouteId, Model, Op),
    ensure_breaker(Key, Opts#{route => RouteId, model => Model, op => Op});
ensure(RouteId, undefined, Op) when is_atom(RouteId), is_atom(Op) ->
    ensure_route(RouteId);
ensure(RouteId, undefined, undefined) when is_atom(RouteId) ->
    ensure_route(RouteId).

-spec ensure_route(atom()) -> pid() | undefined.
ensure_route(RouteId) when is_atom(RouteId) ->
    Key = {route, RouteId},
    ensure_breaker(Key, (route_opts(RouteId))#{route => RouteId}).

%% Read-only: reports what exists rather than building it.
-spec find_route(atom()) -> {ok, pid()} | not_found.
find_route(RouteId) when is_atom(RouteId) ->
    lookup({route, RouteId}).

-spec model_breakers(atom()) ->
    [{binary(), atom() | undefined, pid()}].
model_breakers(RouteId) when is_atom(RouteId) ->
    [{Model, Op, Pid}
     || {{model, _RouteId, Model, Op}, Pid} <- model_entries(RouteId),
        is_process_alive(Pid)].

%% Drops this route's aggregate breaker and every model breaker under
%% it, so the next request builds them from current configuration.
%% Tripped and held-open state goes with them -- that is the point.
-spec reset(atom()) -> ok.
reset(RouteId) when is_atom(RouteId) ->
    ok = drop({route, RouteId}),
    lists:foreach(
        fun({Key, Pid}) -> ok = drop(Key, Pid) end, model_entries(RouteId)).

model_entries(RouteId) ->
    ets:match_object(?TAB, {{model, RouteId, '_', '_'}, '_'}).

drop(Key) ->
    case lookup(Key) of
        {ok, Pid} -> drop(Key, Pid);
        not_found -> ok
    end.

drop(Key, Pid) ->
    true = ets:delete(?TAB, Key),
    terminate(Pid).

terminate(Pid) ->
    case supervisor:terminate_child(?MODULE, Pid) of
        ok -> ok;
        {error, not_found} -> ok
    end.

ensure_breaker(Key, Opts) ->
    case lookup(Key) of
        {ok, Pid} -> Pid;
        not_found -> start_breaker(Key, Opts)
    end.

lookup(Key) ->
    case ets:lookup(?TAB, Key) of
        [{Key, Pid}] when is_pid(Pid) ->
            case is_process_alive(Pid) of
                true -> {ok, Pid};
                false ->
                    ets:delete(?TAB, Key),
                    not_found
            end;
        [] ->
            not_found
    end.

start_breaker(Key, Opts) ->
    case supervisor:start_child(?MODULE, [Opts]) of
        {ok, Pid} ->
            register_breaker(Key, Pid, Opts);
        {error, Reason} ->
            error({circuit_breaker_start_failed, Key, Reason})
    end.

register_breaker(Key, Pid, Opts) ->
    case ets:insert_new(?TAB, {Key, Pid}) of
        true ->
            Pid;
        false ->
            ok = supervisor:terminate_child(?MODULE, Pid),
            case lookup(Key) of
                {ok, Existing} -> Existing;
                not_found -> start_breaker(Key, Opts)
            end
    end.

-spec breaker_opts(atom(), binary(), atom() | undefined) -> map().
breaker_opts(RouteId, Model, Op) ->
    All = application:get_env(
        lachesis, circuit_breaker_opts,
        lachesis_defaults:circuit_breaker_opts()),
    Default = maps:without([per_route, per_model, per_op, route], All),
    PerRoute = maps:get(per_route, All, #{}),
    PerModel = maps:get(per_model, All, #{}),
    PerOp = maps:get(per_op, All, #{}),
    Layers = [
        Default,
        maps:get(RouteId, PerRoute, #{}),
        maps:get(Model, PerModel, #{}),
        maps:get(Op, PerOp, #{}),
        maps:get({Model, Op}, PerOp, #{}),
        maps:get({RouteId, Model, Op}, PerOp, #{})
    ],
    lists:foldl(
        fun(Layer, Acc) -> maps:merge(Acc, Layer) end,
        #{}, Layers).

-spec route_opts(atom()) -> map().
route_opts(RouteId) ->
    All = application:get_env(lachesis, circuit_breaker_opts, #{}),
    Scoped = maps:without(
        [per_route, per_model, per_op, route, failure_threshold], All),
    Route = maps:get(route, All, #{}),
    PerRoute = maps:get(per_route, All, #{}),
    RouteOpts = maps:without(
        [failure_threshold], maps:get(RouteId, PerRoute, #{})),
    Defaults = lachesis_defaults:route_circuit_breaker_opts(),
    maps:merge(maps:merge(maps:merge(Defaults, Scoped), Route), RouteOpts).
