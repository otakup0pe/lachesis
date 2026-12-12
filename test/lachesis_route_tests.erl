-module(lachesis_route_tests).

-include_lib("eunit/include/eunit.hrl").

route_identity_excludes_secret_and_model_test() ->
    {ok, Route} = lachesis:route(route_config()),
    ?assertEqual(
        {anthropic, anthropic_public, agiter_dev},
        lachesis:route_id(Route)),
    ?assertEqual(anthropic_demo, lachesis_route:id(Route)),
    ?assertEqual(<<"claude-haiku-5-5">>, lachesis_route:model(Route)),
    ?assert(lachesis_route:supports(Route, tools)),
    ?assertNot(lachesis_route:supports(Route, embeddings)).

route_capability_must_be_supported_by_backend_test() ->
    Config = route_config(),
    Capabilities = maps:get(capabilities, Config),
    ?assertEqual(
        {error, {unsupported_capability, embeddings}},
        lachesis:route(Config#{capabilities => [embeddings | Capabilities]})).

missing_route_field_fails_test() ->
    Config = maps:remove(endpoint_id, route_config()),
    ?assertEqual(
        {error, {missing_route_field, endpoint_id}},
        lachesis:route(Config)).

%% The pair reads provider-first: what the backend declared, then what
%% this core requires.
provider_contract_version_fails_loudly_test() ->
    Config = (route_config())#{backend => lachesis_bad_version_provider},
    ?assertEqual(
        {error, {provider_error,
                 {incompatible_provider_contract,
                  lachesis_bad_version_provider,
                  lachesis_bad_version_provider:contract_version(),
                  erl_llm:contract_version()}}},
        lachesis:route(Config)).

route_config() ->
    #{
        id => anthropic_demo,
        provider => anthropic,
        backend => lachesis_fake_provider,
        endpoint => <<"https://api.anthropic.com/v1">>,
        endpoint_id => anthropic_public,
        credential_scope => agiter_dev,
        model => <<"claude-haiku-5-5">>,
        capabilities => [chat, tools, structured_output],
        opts => #{max_tokens => 128}
    }.
