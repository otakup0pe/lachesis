-module(lachesis_backend_tests).

-include_lib("eunit/include/eunit.hrl").

backend_dispatch_test_() ->
    {setup,
     fun() ->
         {ok, _} = application:ensure_all_started(lachesis),
         ok = lachesis:register_backend(fake, lachesis_fake_backend)
     end,
     fun(_) ->
         ok = lachesis:unregister_backend(fake),
         application:stop(lachesis)
     end,
     fun(_) -> [
         ?_test(core_owns_model_and_credential_scope()),
         ?_test(unregistered_provider_is_rejected_locally())
     ] end}.

%% chat/2 derives a route from the named provider, so the opts the
%% adapter sees are not the opts the caller passed. `provider' is a
%% routing input and never reaches the adapter; `model' and
%% `credential_scope' come from the route because they are part of its
%% failure-domain identity; and an empty route endpoint means "the
%% adapter's own default", so it is omitted rather than handed down as
%% an empty base URL.
core_owns_model_and_credential_scope() ->
    Messages = messages(),
    Model = <<"fake/model">>,
    {ok, Response} =
        lachesis:chat(Messages, #{provider => fake, model => Model}),
    {ok, #{messages := Echoed, opts := Opts}} =
        erl_llm:provider_data(Response, fake),
    ?assertEqual(Messages, Echoed),
    ?assertNot(maps:is_key(provider, Opts)),
    ?assertEqual(Model, maps:get(model, Opts)),
    ?assert(maps:is_key(credential_scope, Opts)),
    ?assertNot(maps:is_key(endpoint, Opts)).

unregistered_provider_is_rejected_locally() ->
    {error, Error} = lachesis:chat(
        messages(), #{provider => missing, model => <<"fake/model">>}),
    Metadata = erl_llm:error_metadata(Error),
    ?assertEqual(provider_not_registered, erl_llm:error_type(Error)),
    ?assertEqual(missing, maps:get(provider, Metadata)),
    ?assertEqual(local, maps:get(source, Metadata)).

messages() ->
    [erl_llm:new_message(#{role => user, content => <<"hi">>})].

invalid_backend_is_rejected_test_() ->
    {setup,
     fun() -> application:ensure_all_started(lachesis) end,
     fun(_) -> application:stop(lachesis) end,
     fun(_) ->
         [
          ?_assertEqual(
              {error, {provider_unavailable, not_a_backend, nofile}},
              lachesis:register_backend(fake, not_a_backend)),
          ?_assertEqual(
              {error, {provider_id_mismatch, other, fake}},
              lachesis:register_backend(other, lachesis_fake_backend))
         ]
     end}.

opaque_tool_contract_test() ->
    Tool = erl_llm:new_tool(#{
        name => <<"lookup">>,
        description => <<"Look up a value">>,
        parameters => #{<<"type">> => <<"object">>},
        strict => true
    }),
    ?assertEqual(<<"lookup">>, erl_llm:tool_name(Tool)),
    ?assertEqual(<<"Look up a value">>, erl_llm:tool_description(Tool)),
    ?assertEqual(
        #{<<"type">> => <<"object">>},
        erl_llm:tool_parameters(Tool)),
    ?assertEqual(true, erl_llm:tool_strict(Tool)).

opaque_response_contract_test() ->
    Message = erl_llm:new_message(#{
        role => assistant,
        content => <<"done">>
    }),
    Output = erl_llm:new_output(#{
        index => 0,
        message => Message,
        finish_reason => stop
    }),
    Usage = erl_llm:new_usage(#{
        input_tokens => 1,
        output_tokens => 2
    }),
    Response = erl_llm:new_response(#{
        id => <<"response-1">>,
        model => <<"model-1">>,
        outputs => [Output],
        usage => Usage,
        cost => 0.01,
        request_id => <<"request-1">>
    }),
    ?assertEqual(<<"response-1">>, erl_llm:response_id(Response)),
    ?assertEqual(<<"model-1">>, erl_llm:response_model(Response)),
    ?assertEqual([Output], erl_llm:response_outputs(Response)),
    ?assertEqual(stop, erl_llm:output_finish_reason(Output)),
    ?assertEqual(Message, erl_llm:output_message(Output)),
    ?assertEqual(3, erl_llm:usage_total_tokens(
        erl_llm:response_usage(Response))),
    ?assertEqual(0.01, erl_llm:response_cost(Response)),
    ?assertEqual(<<"request-1">>, erl_llm:response_request_id(Response)).

opaque_error_contract_test() ->
    Error = erl_llm:new_error(#{
        type => rate_limited,
        code => 429,
        message => <<"slow down">>,
        metadata => #{retryable => true}
    }),
    ?assertEqual(rate_limited, erl_llm:error_type(Error)),
    ?assertEqual(429, erl_llm:error_code(Error)),
    ?assertEqual(<<"slow down">>, erl_llm:error_message(Error)),
    ?assertEqual(#{retryable => true}, erl_llm:error_metadata(Error)).
