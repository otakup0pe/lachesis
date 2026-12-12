-module(lachesis_provider).

-export([validate/1]).
-export_type([error/0]).

-type error() ::
    {invalid_provider_module, term()} |
    {provider_unavailable, module(), badfile | embedded | nofile |
                                     on_load_failure} |
    {missing_provider_callback, module(), {atom(), 0 | 1 | 2}} |
    {incompatible_provider_contract, module(), term(), pos_integer()} |
    {invalid_provider_id, module(), term()} |
    {invalid_provider_capabilities, module(), term()}.

-spec validate(module()) -> ok | {error, error()}.
validate(Module) when is_atom(Module) ->
    case code:ensure_loaded(Module) of
        {module, Module} ->
            validate_contract(Module);
        {error, Reason} ->
            {error, {provider_unavailable, Module, Reason}}
    end;
validate(Module) ->
    {error, {invalid_provider_module, Module}}.

validate_contract(Module) ->
    Required = [
        {contract_version, 0}, {id, 0}, {capabilities, 0}, {send_chat, 2}
    ],
    case missing_callback(Module, Required) of
        none ->
            validate_version(Module);
        Callback ->
            {error, {missing_provider_callback, Module, Callback}}
    end.

validate_version(Module) ->
    Expected = erl_llm:contract_version(),
    case Module:contract_version() of
        Expected ->
            validate_metadata(Module);
        Version ->
            {error, {incompatible_provider_contract,
                     Module, Version, Expected}}
    end.

validate_metadata(Module) ->
    case Module:id() of
        Id when is_atom(Id) ->
            validate_capabilities(Module, Module:capabilities());
        Id ->
            {error, {invalid_provider_id, Module, Id}}
    end.

validate_capabilities(Module, Capabilities)
  when is_list(Capabilities) ->
    case lists:all(fun valid_capability/1, Capabilities) of
        true -> validate_capability_callbacks(Module, Capabilities);
        false -> {error, {invalid_provider_capabilities,
                          Module, Capabilities}}
    end;
validate_capabilities(Module, Capabilities) ->
    {error, {invalid_provider_capabilities, Module, Capabilities}}.

validate_capability_callbacks(Module, Capabilities) ->
    Required = [{send_embeddings, 2} ||
                   lists:member(embeddings, Capabilities)],
    case missing_callback(Module, Required) of
        none -> ok;
        Callback -> {error, {missing_provider_callback, Module, Callback}}
    end.

valid_capability(chat) -> true;
valid_capability(streaming) -> true;
valid_capability(tools) -> true;
valid_capability(structured_output) -> true;
valid_capability(embeddings) -> true;
valid_capability(cache_control) -> true;
valid_capability(reasoning) -> true;
valid_capability(_) -> false.

missing_callback(_Module, []) ->
    none;
missing_callback(Module, [{Name, Arity} = Callback | Rest]) ->
    case erlang:function_exported(Module, Name, Arity) of
        true -> missing_callback(Module, Rest);
        false -> Callback
    end.
