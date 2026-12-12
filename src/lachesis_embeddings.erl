-module(lachesis_embeddings).
%% @private

-export([run/3]).

-spec run(lachesis:route(), binary() | [binary()], map()) ->
    {ok, erl_llm:embedding_response()} | {error, erl_llm:error()}.
run(Route, Input, Opts) when is_map(Opts) ->
    case valid_input(Input) of
        true ->
            Backend = lachesis_route:backend(Route),
            SendOpts = lachesis_request:send_opts(Route, Opts),
            lachesis:invoke(Route, #{
                name => operation(Opts),
                capabilities => [embeddings],
                breaker => model,
                retry => lachesis_retry:from_options(Opts),
                conformance => embedding_response,
                record => outcome,
                attempt => fun() ->
                    Backend:send_embeddings(Input, SendOpts)
                end
            });
        false ->
            {error, erl_llm:new_error(#{
                type => invalid_request,
                message => <<"embeddings require a binary or non-empty list of binaries">>,
                metadata => #{
                    source => local,
                    reason => invalid_embedding_input
                }
            })}
    end.

valid_input(Input) when is_binary(Input) ->
    true;
valid_input([_ | _] = Inputs) ->
    lists:all(fun is_binary/1, Inputs);
valid_input([]) ->
    false.

operation(Opts) ->
    case maps:get(operation, Opts, embeddings) of
        Operation when is_atom(Operation) -> Operation
    end.

