-module(lachesis_backend_registry).
-behaviour(gen_server).

-export([start_link/0, register/2, unregister/1, resolve/1]).
-export([init/1, handle_call/3, handle_cast/2]).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

register(Provider, Backend) when is_atom(Provider), is_atom(Backend) ->
    gen_server:call(?MODULE, {register, Provider, Backend}).

unregister(Provider) when is_atom(Provider) ->
    gen_server:call(?MODULE, {unregister, Provider}).

resolve(Provider) when is_atom(Provider) ->
    gen_server:call(?MODULE, {resolve, Provider}).

init([]) ->
    {ok, #{}}.

handle_call({register, Provider, Backend}, _From, Backends) ->
    case lachesis_provider:validate(Backend) of
        ok ->
            register_validated(Provider, Backend, Backends);
        {error, Reason} ->
            {reply, {error, Reason}, Backends}
    end;
handle_call({unregister, Provider}, _From, Backends) ->
    {reply, ok, maps:remove(Provider, Backends)};
handle_call({resolve, Provider}, _From, Backends) ->
    Reply = case maps:find(Provider, Backends) of
        {ok, Backend} -> {ok, Backend};
        error -> {error, {provider_not_registered, Provider}}
    end,
    {reply, Reply, Backends}.

handle_cast(Request, Backends) ->
    {stop, {unexpected_cast, Request}, Backends}.

register_validated(Provider, Backend, Backends) ->
    case Backend:id() of
        Provider ->
            {reply, ok, Backends#{Provider => Backend}};
        BackendId ->
            {reply,
             {error, {provider_id_mismatch, Provider, BackendId}},
             Backends}
    end.
