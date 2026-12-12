-module(lachesis_embeddings_tests).

-include_lib("eunit/include/eunit.hrl").

embedding_operation_test_() ->
    {setup,
     fun() ->
         {ok, Apps} = application:ensure_all_started(lachesis),
         Apps
     end,
     fun(Apps) ->
         lists:foreach(fun application:stop/1, lists:reverse(Apps)),
         lachesis_fake_backend:reset()
     end,
     fun(_) -> [
         ?_test(embeddings_are_neutral_and_routed()),
         ?_test(missing_capability_is_rejected_before_io()),
         ?_test(invalid_input_is_rejected_before_io()),
         ?_test(invalid_backoff_is_rejected_before_io())
     ] end}.

embeddings_are_neutral_and_routed() ->
    Route = route(embeddings_route, [embeddings]),
    Input = [<<"first">>, <<"second">>],
    {ok, Response} = lachesis:embeddings(Route, Input, #{
        operation => memory_embedding,
        max_retries => 2,
        backoff => #{base_ms => 1, max_ms => 1, jitter => 0}
    }),
    Embeddings = erl_llm:embedding_response_embeddings(Response),
    ?assertEqual([0, 1], [erl_llm:embedding_index(E) || E <- Embeddings]),
    ?assertEqual([[5.0], [6.0]],
                 [erl_llm:embedding_vector(E) || E <- Embeddings]),
    ?assertEqual(<<"fake/model">>,
                 erl_llm:embedding_response_model(Response)),
    {ok, #{input := Input, opts := SeenOpts}} =
        erl_llm:provider_data(Response, fake),
    ?assertNot(maps:is_key(max_retries, SeenOpts)),
    ?assertNot(maps:is_key(backoff, SeenOpts)),
    ?assertEqual(<<"fake/model">>, maps:get(model, SeenOpts)),
    ?assertEqual(embedding_tests, maps:get(credential_scope, SeenOpts)).

missing_capability_is_rejected_before_io() ->
    Route = route(embedding_capability_route, [chat]),
    Before = lachesis_fake_backend:calls(),
    {error, Error} = lachesis:embeddings(Route, <<"text">>, #{}),
    ?assertEqual(unsupported_capability, erl_llm:error_type(Error)),
    ?assertEqual(embeddings,
                 maps:get(capability, erl_llm:error_metadata(Error))),
    ?assertEqual(Before, lachesis_fake_backend:calls()).

invalid_input_is_rejected_before_io() ->
    Route = route(embedding_invalid_input_route, [embeddings]),
    Before = lachesis_fake_backend:calls(),
    {error, Error} = lachesis:embeddings(Route, [<<"valid">>, invalid], #{}),
    ?assertEqual(invalid_request, erl_llm:error_type(Error)),
    ?assertEqual(invalid_embedding_input,
                 maps:get(reason, erl_llm:error_metadata(Error))),
    ?assertEqual(Before, lachesis_fake_backend:calls()).

invalid_backoff_is_rejected_before_io() ->
    Route = route(embedding_invalid_backoff_route, [embeddings]),
    Before = lachesis_fake_backend:calls(),
    {error, Error} = lachesis:embeddings(
        Route, <<"text">>, #{backoff => #{base_ms => -1}}),
    ?assertEqual(invalid_request, erl_llm:error_type(Error)),
    ?assertEqual({invalid_retry_policy, {backoff, {invalid_value, base_ms}}},
                 maps:get(reason, erl_llm:error_metadata(Error))),
    ?assertEqual(Before, lachesis_fake_backend:calls()).

advertised_embedding_capability_requires_callback_test() ->
    ?assertEqual(
        {error, {missing_provider_callback,
                 lachesis_missing_embedding_backend,
                 {send_embeddings, 2}}},
        lachesis:validate_provider(lachesis_missing_embedding_backend)).

route(Id, Capabilities) ->
    {ok, Route} = lachesis:route(#{
        id => Id,
        provider => fake,
        backend => lachesis_fake_backend,
        endpoint => <<>>,
        endpoint_id => default,
        credential_scope => embedding_tests,
        model => <<"fake/model">>,
        capabilities => Capabilities
    }),
    Route.
