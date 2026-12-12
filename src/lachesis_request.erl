-module(lachesis_request).
%% @private

%% @doc The chat operation.
%%
%% Everything chat shares with the other verbs -- capability admission,
%% rate limiting, circuit breaking, the in-flight semaphore, retry,
%% hold-open, result conformance and telemetry -- belongs to
%% {@link lachesis_envelope}. What is left here is what makes chat
%% chat: the single adapter call, the capabilities a given opts map
%% requires, and the opts the route contributes.

-export([chat/3, send_opts/2, strip_controls/1]).

%% Core policy knobs. Stripped before the adapter sees the options: the
%% contract forbids a provider from retrying, so handing it a retry
%% budget would be an invitation to.
%%
%% `provider' is deliberately NOT stripped. It is the route selector only
%% in lachesis:chat/2's convenience path, which removes it before calling
%% chat/3 -- and it is a real wire field for at least one adapter
%% (OpenRouter's routing-preferences object), so stripping it here would
%% silently discard caller intent.
-define(CORE_CONTROL_KEYS, [max_retries, backoff, operation]).

-spec chat(lachesis_route:route(), [erl_llm:message()], map()) ->
    {ok, erl_llm:response()} | {error, erl_llm:error()}.
chat(Route, Messages, Opts) when is_list(Messages), is_map(Opts) ->
    Backend = lachesis_route:backend(Route),
    SendOpts = send_opts(Route, Opts),
    lachesis_envelope:run(Route, #{
        name => operation(Opts),
        capabilities => required_capabilities(Opts),
        breaker => model,
        retry => lachesis_retry:from_options(Opts),
        conformance => response,
        record => outcome,
        attempt => fun() -> Backend:send_chat(Messages, SendOpts) end
    }).

%% A caller may label the request with what it is FOR. The label is the
%% operation axis of the breaker key and the telemetry metadata, so two
%% workloads sharing a model can fail independently; it never changes
%% which capabilities chat needs.
operation(Opts) ->
    case maps:get(operation, Opts, chat) of
        Operation when is_atom(Operation) -> Operation
    end.

%% Model, endpoint and credential scope participate in the failure-domain
%% keys above, so a caller-supplied override would make those keys a lie.
%% An empty endpoint means "use the adapter's own default", so it is
%% omitted rather than handed down as an empty base URL.
send_opts(Route, Opts) ->
    Merged = maps:merge(lachesis_route:opts(Route), Opts),
    Base = (strip_controls(Merged))#{
        model => lachesis_route:model(Route),
        credential_scope => lachesis_route:credential_scope(Route)
    },
    case lachesis_route:endpoint(Route) of
        <<>> -> maps:remove(endpoint, Base);
        Endpoint -> Base#{endpoint => Endpoint}
    end.

strip_controls(Opts) ->
    maps:without(?CORE_CONTROL_KEYS, Opts).

required_capabilities(Opts) ->
    [chat] ++
        [tools || requests_tools(Opts)] ++
        [structured_output || requests_structured_output(Opts)].

requests_tools(Opts) ->
    case maps:get(tools, Opts, []) of
        [_ | _] -> true;
        [] -> false
    end.

%% output_config carries more than one axis -- a structured-output
%% `format' and a provider's effort/reasoning knobs -- so presence of
%% the key alone does not mean structured output was requested.
requests_structured_output(Opts) ->
    maps:is_key(response_format, Opts) orelse
        declares_format(maps:get(output_config, Opts, #{})).

declares_format(Config) when is_map(Config) ->
    maps:is_key(format, Config) orelse maps:is_key(<<"format">>, Config).

