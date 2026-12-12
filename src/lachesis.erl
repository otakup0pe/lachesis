-module(lachesis).
-behaviour(erl_llm_orchestrator).

-moduledoc """
Run chat, embeddings, and provider-defined operations over the `erl_llm` value contract.

Start the Lachesis OTP application and the provider adapter you want to use.
Use `chat/2` or `embeddings/2` with a registered provider, or build a
route with `route/1` to specify the backend, endpoint and credential scope.
The application chooses any fallback route.

Requests share the route's capacity and breaker state. Each adapter does
one upstream attempt. Lachesis owns admission, retries, and telemetry.
""".

-export([orchestration_version/0, route/1, route_id/1, validate_provider/1]).
-export([profile/1, profile_name/1, profile_provider/1,
         profile_model/1, profile_options/1]).
-export([chat/1, chat/2, chat/3, validate_chat_opts/1]).
-export([embeddings/2, embeddings/3]).
-export([invoke/2, outcome_recorder/2, record_outcome/2]).
-export([register_backend/2, unregister_backend/1]).
-export([reset_route/1, reconfigure_route/2, route_state/1]).
-export_type([route/0, route_error/0, profile/0, profile_error/0]).
-export_type([route_id/0, route_config_error/0, route_state/0]).
-export_type([operation/0, retry_policy/0, outcome_scope/0, outcome_recorder/0]).

-doc """
Validated route built by `route/1`.
""".
-type route() :: lachesis_route:route().
-doc """
Reason a route configuration or its backend could not be accepted.
""".
-type route_error() :: lachesis_route:error().
-doc """
Named provider, model, and options bundle built by `profile/1`.
""".
-type profile() :: lachesis_profile:profile().
-doc """
Reason a profile could not be validated.
""".
-type profile_error() :: lachesis_profile:error().
-doc """
Atom from the route configuration's `id` field, used by the administration calls.
""".
-type route_id() :: atom().
-type route_section() ::
    rate_limiter | in_flight | route_breaker | model_breakers.
-doc """
Rejected live route configuration change.
""".
-type route_config_error() ::
    {immutable_route_field, atom()} |
    {unknown_route_option, atom() | {atom(), atom()}} |
    {invalid_route_option, route_section() | {atom(), atom()}, term()}.
-doc """
Snapshot of the initialized limiters and breakers for a route.
""".
-type route_state() :: #{
    route := route_id(),
    rate_limiter := lachesis_rate_limiter:info() | undefined,
    in_flight := lachesis_in_flight:info() | undefined,
    route_breaker := lachesis_circuit_breaker:info() | undefined,
    model_breakers := [lachesis_circuit_breaker:info()]
}.
-doc """
Provider-defined operation containing a single upstream attempt.

- `name` labels the operation in telemetry.
- `capabilities` must be enabled on the route.
- `breaker` selects a model breaker or the aggregate route breaker.
- `retry` controls how many times Lachesis may repeat the attempt.
- `conformance` requires a neutral response, a neutral embedding response,
  or an arbitrary successful value with neutral errors (`outcome`).
- `record` is `outcome` for a completed call or `deferred` when a stream
  monitor will report its eventual health.
- `attempt` returns an `{ok, Value}` or an `{error, Error}` with an `erl_llm` error.
""".
-type operation() :: #{
    name := atom(),
    capabilities := [erl_llm_backend:capability()],
    breaker := model | route,
    retry := retry_policy(),
    conformance := response | embedding_response | outcome,
    record := outcome | deferred,
    attempt := fun(() -> {ok, term()} | {error, erl_llm:error()})
}.

-doc """
Retry budget for provider operations. `never` or a zero budget allows one attempt.
""".
-type retry_policy() :: never | #{max_retries := non_neg_integer(), backoff := map()}.

-doc """
Operation name and breaker scope used to obtain a deferred recorder.
""".
-type outcome_scope() :: #{name := atom(), breaker := model | route, _ => _}.

-doc """
Handle for reporting the completed health of a deferred operation.
Obtain one from `outcome_recorder/2` and pass it to `record_outcome/2`.
""".
-type outcome_recorder() :: #{'$lachesis' := recorder, breakers := nonempty_list(pid())}.

-doc """
Version of the `erl_llm_orchestrator` interface supported by Lachesis.
""".
-spec orchestration_version() -> 1.
orchestration_version() ->
    1.

-doc """
Validate an explicit route for a provider endpoint and credential scope.

Supply `id`, `provider`, `backend`, `endpoint`, `endpoint_id`,
`credential_scope`, `model` and `capabilities`. An empty binary `endpoint`
uses the adapter's default. Use stable atoms for the endpoint ID and
credential scope. Pass adapter defaults as an optional `opts` map.
""".
-spec route(map()) -> {ok, route()} | {error, route_error()}.
route(Config) ->
    lachesis_route:new(Config).

-doc """
Return the provider, endpoint ID, and credential scope that identify the route's failure domain.
""".
-spec route_id(route()) -> lachesis_route:identity().
route_id(Route) ->
    lachesis_route:identity(Route).

-doc """
Validate a named provider/model configuration before using it in an application.

Supply non-empty binary `name` and `model` values, a registered `provider`,
and an `options` map. The provider's local option checks run at construction.
""".
-spec profile(map()) -> {ok, profile()} | {error, profile_error()}.
profile(Config) ->
    lachesis_profile:new(Config).

-doc """
Return the profile's name as a binary.
""".
-spec profile_name(profile()) -> binary().
profile_name(Profile) ->
    lachesis_profile:name(Profile).

-doc """
Return the profile's registered provider ID.
""".
-spec profile_provider(profile()) -> atom().
profile_provider(Profile) ->
    lachesis_profile:provider(Profile).

-doc """
Return the model selected by the profile.
""".
-spec profile_model(profile()) -> binary().
profile_model(Profile) ->
    lachesis_profile:model(Profile).

-doc """
Return the options supplied when the profile was built.
""".
-spec profile_options(profile()) -> map().
profile_options(Profile) ->
    lachesis_profile:options(Profile).

-doc """
Check whether a module implements the backend contract required by Lachesis.

The module must expose `contract_version/0`, `id/0`, `capabilities/0`
and `send_chat/2`. An adapter advertising `embeddings` must also implement
`send_embeddings/2`. The contract version must match `erl_llm:contract_version/0`.
""".
-spec validate_provider(module()) -> ok | {error, lachesis_provider:error()}.
validate_provider(Module) ->
    lachesis_provider:validate(Module).

-doc false.
-spec chat([erl_llm:message()]) ->
    {ok, erl_llm:response()} | {error, erl_llm:error()}.
chat(Messages) ->
    chat(Messages, #{}).

-doc """
Send a chat request through a registered provider with a non-empty binary `model`.

`provider` defaults to the application's `default_provider` setting, which
ships as `openrouter`. Set `operation` to an atom to distinguish workloads
in telemetry and breaker accounting. Set `max_retries` to control retries and `backoff` to tune the delay.
Other options are interpreted by the backend.
""".
-spec chat([erl_llm:message()], map()) ->
    {ok, erl_llm:response()} | {error, erl_llm:error()}.
chat(Messages, Opts) when is_list(Messages), is_map(Opts) ->
    case derived_route(Opts) of
        {ok, Route} ->
            chat(Route, Messages, maps:without([provider], Opts));
        {error, _} = Error ->
            Error
    end.

-doc """
Send chat on an explicit route. The route selects the backend and model. Call options can supply generation settings and a retry budget.
""".
-spec chat(route(), [erl_llm:message()], map()) ->
    {ok, erl_llm:response()} | {error, erl_llm:error()}.
chat(Route, Messages, Opts) when is_list(Messages), is_map(Opts) ->
    lachesis_request:chat(Route, Messages, Opts).

-doc """
Embed one string or a list of strings through a registered provider. Supply a non-empty binary `model` and, where needed, a `provider`.
""".
-spec embeddings(binary() | [binary()], map()) ->
    {ok, erl_llm:embedding_response()} | {error, erl_llm:error()}.
embeddings(Input, Opts) when is_map(Opts) ->
    case derived_route(Opts) of
        {ok, Route} ->
            embeddings(Route, Input, maps:without([provider], Opts));
        {error, _} = Error ->
            Error
    end.

-doc """
Embed input on an explicit route that declares the `embeddings` capability.
""".
-spec embeddings(route(), binary() | [binary()], map()) ->
    {ok, erl_llm:embedding_response()} | {error, erl_llm:error()}.
embeddings(Route, Input, Opts) when is_map(Opts) ->
    lachesis_embeddings:run(Route, Input, Opts).

-doc """
Run a provider-defined operation under the route's resilience policy.

The operation supplies one attempt. Lachesis checks capability and capacity,
tracks breaker health, applies the retry budget, and emits request telemetry.
""".
-spec invoke(route(), operation()) ->
    {ok, term()} | {error, erl_llm:error()}.
invoke(Route, Operation) when is_map(Operation) ->
    lachesis_envelope:run(Route, Operation).

-doc """
Get a reporter for a deferred operation, such as a stream. Use the operation's name and breaker scope to report to the expected failure domain.
""".
-spec outcome_recorder(route(), outcome_scope()) -> outcome_recorder().
outcome_recorder(Route, Scope) when is_map(Scope) ->
    lachesis_envelope:recorder(Route, Scope).

-doc """
Report the final success or failure of a deferred operation. The operation's monitor calls this once when the outcome is known.
""".
-spec record_outcome(outcome_recorder(), success | failure) -> ok.
record_outcome(Recorder, Outcome) ->
    lachesis_envelope:record_outcome(Recorder, Outcome).

derived_route(Opts) ->
    Provider = maps:get(provider, Opts, default_provider()),
    case lachesis_backend_registry:resolve(Provider) of
        {ok, Backend} ->
            derived_route(Provider, Backend, Opts);
        {error, {provider_not_registered, Provider}} ->
            {error, erl_llm:new_error(#{
                type => provider_not_registered,
                message => <<"LLM provider is not registered">>,
                metadata => #{source => local, provider => Provider}
            })}
    end.

%% An empty endpoint means "whatever the adapter's own default is";
%% lachesis_request omits it rather than passing an empty base URL.
%% endpoint_id and credential_scope are `default', so the derived
%% route's failure-domain identity is {Provider, default, default}.
derived_route(Provider, Backend, Opts) ->
    case maps:get(model, Opts, undefined) of
        Model when is_binary(Model), byte_size(Model) > 0 ->
            lachesis_route:new(#{
                id => Provider,
                provider => Provider,
                backend => Backend,
                endpoint => maps:get(endpoint, Opts, <<>>),
                endpoint_id => default,
                credential_scope => default,
                model => Model,
                capabilities => Backend:capabilities()
            });
        Invalid ->
            {error, erl_llm:new_error(#{
                type => invalid_request,
                message => <<"chat/2 requires a non-empty binary model">>,
                metadata => #{
                    source => local,
                    provider => Provider,
                    model => Invalid
                }
            })}
    end.

-doc """
Check retry settings and run the registered backend's local option validation if it implements `validate_chat_opts/1`.
""".
-spec validate_chat_opts(map()) -> ok | {error, term()}.
validate_chat_opts(Opts) when is_map(Opts) ->
    case lachesis_retry:validate(lachesis_retry:from_options(Opts)) of
        ok -> validate_backend_opts(Opts);
        {error, Reason} -> {error, {invalid_retry_policy, Reason}}
    end.

validate_backend_opts(Opts) ->
    Provider = maps:get(provider, Opts, default_provider()),
    case lachesis_backend_registry:resolve(Provider) of
        {ok, Backend} ->
            case erlang:function_exported(Backend, validate_chat_opts, 1) of
                true -> Backend:validate_chat_opts(
                    lachesis_request:strip_controls(Opts));
                false -> ok
            end;
        {error, _} = Error -> Error
    end.

-doc """
Register a backend module under its `id/0` once the Lachesis OTP application is running. Registering the same ID again replaces the current module.
""".
-spec register_backend(atom(), module()) -> ok | {error, term()}.
register_backend(Provider, Backend) ->
    _ = code:ensure_loaded(Backend),
    lachesis_backend_registry:register(Provider, Backend).

-doc """
Remove a provider from future registry lookups. Explicit routes retain their backend module.
""".
-spec unregister_backend(atom()) -> ok.
unregister_backend(Provider) ->
    lachesis_backend_registry:unregister(Provider).

-doc """
Discard the route's live limiters and breakers. The next request recreates them from application configuration. Requests already using those processes may be disrupted.
""".
-spec reset_route(route_id()) -> ok.
reset_route(RouteId) when is_atom(RouteId) ->
    lachesis_route_admin:reset(RouteId).

-doc """
Change the route's running resilience processes while preserving their accounting.

Pass any of `rate_limiter`, `in_flight`, `route_breaker`, and `model_breakers`
as map keys, with the new options nested under each. For example:

```erlang
lachesis:reconfigure_route(example, #{
    rate_limiter => #{max_tokens => 120, refill_interval => 60000},
    in_flight => #{max_in_flight => 4}
}).
```

The application environment remains the configuration source after a reset
or restart. Route identity is immutable.
""".
-spec reconfigure_route(route_id(), map()) ->
    ok | {error, route_config_error()}.
reconfigure_route(RouteId, Opts) when is_atom(RouteId), is_map(Opts) ->
    lachesis_route_admin:reconfigure(RouteId, Opts).

-doc """
Read the route's live limiter and breaker status. An uninitialized primitive is reported as `undefined` without starting a process.
""".
-spec route_state(route_id()) -> route_state().
route_state(RouteId) when is_atom(RouteId) ->
    lachesis_route_admin:state(RouteId).

default_provider() ->
    application:get_env(lachesis, default_provider, openrouter).
