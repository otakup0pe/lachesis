-module(lachesis_rate_limiter_sup).
-behaviour(supervisor).

-export([start_link/0, ensure/1, find/1, reset/1, route_opts/1]).
-export([init/1]).

-define(TAB, lachesis_rate_limiter_registry).
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    _ = ets:new(?TAB, [named_table, public, set, {read_concurrency, true}]),
    SupFlags = #{strategy => simple_one_for_one, intensity => 10, period => 60},
    ChildSpec = #{
        id => lachesis_rate_limiter,
        start => {lachesis_rate_limiter, start_link, []},
        restart => temporary,
        type => worker
    },
    {ok, {SupFlags, [ChildSpec]}}.

-spec ensure(atom()) -> pid() | undefined.
ensure(RouteId) when is_atom(RouteId) ->
    case lookup(RouteId) of
        {ok, Pid} -> Pid;
        not_found -> start_limiter(RouteId)
    end.

%% Read-only: reports what exists rather than building it.
-spec find(atom()) -> {ok, pid()} | not_found.
find(RouteId) when is_atom(RouteId) ->
    lookup(RouteId).

%% Drops the bucket so the next request builds a fresh one from current
%% configuration. A request already holding this pid loses it, which is
%% why this is the explicit per-route reset and not something the
%% request path does on its own.
-spec reset(atom()) -> ok.
reset(RouteId) when is_atom(RouteId) ->
    case lookup(RouteId) of
        {ok, Pid} ->
            true = ets:delete(?TAB, RouteId),
            terminate(Pid);
        not_found ->
            ok
    end.

-spec route_opts(atom()) -> map().
route_opts(RouteId) ->
    Defaults = lachesis_defaults:rate_limiter_opts(),
    All = application:get_env(lachesis, rate_limiter_opts, Defaults),
    Default = maps:merge(Defaults, maps:without([per_route], All)),
    PerRoute = maps:get(per_route, All, #{}),
    maps:merge(Default, maps:get(RouteId, PerRoute, #{})).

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

start_limiter(RouteId) ->
    case supervisor:start_child(?MODULE, [route_opts(RouteId)]) of
        {ok, Pid} ->
            register_limiter(RouteId, Pid);
        {error, Reason} ->
            error({rate_limiter_start_failed, RouteId, Reason})
    end.

register_limiter(RouteId, Pid) ->
    case ets:insert_new(?TAB, {RouteId, Pid}) of
        true ->
            Pid;
        false ->
            ok = supervisor:terminate_child(?MODULE, Pid),
            case lookup(RouteId) of
                {ok, Existing} -> Existing;
                not_found -> start_limiter(RouteId)
            end
    end.

terminate(Pid) ->
    case supervisor:terminate_child(?MODULE, Pid) of
        ok -> ok;
        {error, not_found} -> ok
    end.
