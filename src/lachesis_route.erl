-module(lachesis_route).

-export([
    new/1,
    id/1,
    identity/1,
    provider/1,
    backend/1,
    endpoint/1,
    endpoint_id/1,
    credential_scope/1,
    model/1,
    capabilities/1,
    supports/2,
    opts/1
]).
-export_type([route/0, identity/0, error/0]).

-opaque route() :: #{
    id := atom(),
    provider := atom(),
    backend := module(),
    endpoint := binary(),
    endpoint_id := atom(),
    credential_scope := atom(),
    model := binary(),
    capabilities := [erl_llm_backend:capability()],
    opts := map()
}.
-type identity() :: {atom(), atom(), atom()}.
-type error() ::
    {missing_route_field, atom()} |
    {invalid_route_field, atom(), term()} |
    {unsupported_capability, atom()} |
    {provider_error, term()}.

-spec new(map()) -> {ok, route()} | {error, error()}.
new(Config) when is_map(Config) ->
    Required = [id, provider, backend, endpoint, endpoint_id,
                credential_scope, model, capabilities],
    case missing_field(Config, Required) of
        none -> validate(Config);
        Field -> {error, {missing_route_field, Field}}
    end;
new(Other) ->
    {error, {invalid_route_field, route, Other}}.

validate(Config) ->
    Validators = [
        {id, fun is_atom/1},
        {provider, fun is_atom/1},
        {backend, fun is_atom/1},
        {endpoint, fun is_binary/1},
        {endpoint_id, fun is_atom/1},
        {credential_scope, fun is_atom/1},
        {model, fun is_binary/1},
        {capabilities, fun valid_capabilities/1}
    ],
    case invalid_field(Config, Validators) of
        none ->
            validate_backend(Config);
        {Field, Value} ->
            {error, {invalid_route_field, Field, Value}}
    end.

validate_backend(Config) ->
    Backend = maps:get(backend, Config),
    Provider = maps:get(provider, Config),
    case lachesis_provider:validate(Backend) of
        ok ->
            case Backend:id() of
                Provider ->
                    validate_backend_capabilities(Config, Backend);
                BackendId ->
                    {error, {provider_error,
                             {provider_id_mismatch, Provider, BackendId}}}
            end;
        {error, Reason} ->
            {error, {provider_error, Reason}}
    end.

validate_backend_capabilities(Config, Backend) ->
    Supported = Backend:capabilities(),
    Capabilities = maps:get(capabilities, Config),
    case [Cap || Cap <- Capabilities, not lists:member(Cap, Supported)] of
        [] ->
            {ok, maps:with(
                [id, provider, backend, endpoint, endpoint_id,
                 credential_scope, model, capabilities, opts],
                maps:put(opts, maps:get(opts, Config, #{}), Config))};
        [Unsupported | _] ->
            {error, {unsupported_capability, Unsupported}}
    end.

-spec id(route()) -> atom().
id(Route) -> maps:get(id, Route).

-spec identity(route()) -> identity().
identity(Route) ->
    {provider(Route), maps:get(endpoint_id, Route),
     maps:get(credential_scope, Route)}.

-spec provider(route()) -> atom().
provider(Route) -> maps:get(provider, Route).

-spec backend(route()) -> module().
backend(Route) -> maps:get(backend, Route).

-spec endpoint(route()) -> binary().
endpoint(Route) -> maps:get(endpoint, Route).

-spec endpoint_id(route()) -> atom().
endpoint_id(Route) -> maps:get(endpoint_id, Route).

-spec credential_scope(route()) -> atom().
credential_scope(Route) -> maps:get(credential_scope, Route).

-spec model(route()) -> binary().
model(Route) -> maps:get(model, Route).

-spec capabilities(route()) -> [erl_llm_backend:capability()].
capabilities(Route) -> maps:get(capabilities, Route).

-spec supports(route(), erl_llm_backend:capability()) -> boolean().
supports(Route, Capability) ->
    lists:member(Capability, capabilities(Route)).

-spec opts(route()) -> map().
opts(Route) -> maps:get(opts, Route).

missing_field(_Config, []) -> none;
missing_field(Config, [Field | Rest]) ->
    case maps:is_key(Field, Config) of
        true -> missing_field(Config, Rest);
        false -> Field
    end.

invalid_field(_Config, []) -> none;
invalid_field(Config, [{Field, Predicate} | Rest]) ->
    Value = maps:get(Field, Config),
    case Predicate(Value) of
        true -> invalid_field(Config, Rest);
        false -> {Field, Value}
    end.

valid_capabilities(Value) when is_list(Value) ->
    lists:all(fun is_atom/1, Value);
valid_capabilities(_) ->
    false.
