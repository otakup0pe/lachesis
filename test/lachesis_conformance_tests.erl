-module(lachesis_conformance_tests).

-include_lib("eunit/include/eunit.hrl").

neutral_result_conformance_test() ->
    Message = erl_llm:new_message(#{
        role => assistant,
        content => <<"done">>
    }),
    Output = erl_llm:new_output(#{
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
        request_id => <<"request-1">>
    }),
    Error = erl_llm:new_error(#{
        type => rate_limited,
        code => 429,
        message => <<"slow down">>,
        metadata => #{retryable => true}
    }),
    ?assertEqual(ok, erl_llm:validate_result({ok, Response})),
    ?assertEqual(ok, erl_llm:validate_result({error, Error})).

malformed_result_fails_conformance_test() ->
    ?assertEqual(
        {error, {invalid_response, #{choices => []}}},
        erl_llm:validate_result({ok, #{choices => []}})),
    ?assertEqual(
        {error, {invalid_error, timeout}},
        erl_llm:validate_result({error, timeout})),
    ?assertEqual(
        {error, {invalid_provider_return, ok}},
        erl_llm:validate_result(ok)).
