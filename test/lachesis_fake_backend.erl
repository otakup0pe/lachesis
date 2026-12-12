-module(lachesis_fake_backend).
-behaviour(erl_llm_backend).

-export([contract_version/0, id/0, capabilities/0, send_chat/2,
         validate_chat_opts/1, send_embeddings/2]).
-export([script/1, calls/0, reset/0]).

-define(SCRIPT, fake_backend_script).
-define(CALLS, fake_backend_calls).

contract_version() -> 2.
id() -> fake.
capabilities() -> [chat, streaming, tools, structured_output, embeddings].

validate_chat_opts(#{profile_option := accepted}) ->
    ok;
validate_chat_opts(#{profile_option := rejected}) ->
    {error, {unsupported_parameter, profile_option}};
validate_chat_opts(Opts) when is_map(Opts) ->
    ok.

%% A scripted outcome list drives the core's retry, breaker and
%% hold-open policy deterministically: each send_chat consumes one
%% entry, and an exhausted script echoes the request back as success.
%% Accepted entries:
%% ok | {error, Type} | {error, Type, Metadata} | {error, Type, Code, Metadata}
%% | {raise, Reason}.
%%
%% `{raise, Reason}' models a provider that crashes rather than
%% returning, which is how the core's release-on-exception path is
%% exercised.
-spec script([ok | {error, atom()} | {error, atom(), map()} |
              {error, atom(), integer(), map()} | {raise, term()}]) -> ok.
script(Outcomes) when is_list(Outcomes) ->
    application:set_env(lachesis, ?SCRIPT, Outcomes),
    application:set_env(lachesis, ?CALLS, 0).

-spec calls() -> non_neg_integer().
calls() ->
    application:get_env(lachesis, ?CALLS, 0).

-spec reset() -> ok.
reset() ->
    application:unset_env(lachesis, ?SCRIPT),
    application:unset_env(lachesis, ?CALLS).

-spec send_chat([erl_llm:message()], map()) ->
    {ok, erl_llm:response()} | {error, erl_llm:error()}.
send_chat(Messages, Opts) ->
    application:set_env(lachesis, ?CALLS, calls() + 1),
    case application:get_env(lachesis, ?SCRIPT, []) of
        [] ->
            {ok, echo(Messages, Opts)};
        [Outcome | Rest] ->
            application:set_env(lachesis, ?SCRIPT, Rest),
            outcome(Outcome, Messages, Opts)
    end.

send_embeddings(Input, Opts) ->
    application:set_env(lachesis, ?CALLS, calls() + 1),
    Inputs = case Input of
        Text when is_binary(Text) -> [Text];
        Texts when is_list(Texts) -> Texts
    end,
    Embeddings = [
        erl_llm:new_embedding(#{
            index => Index,
            vector => [float(byte_size(Text))]
        })
        || {Index, Text} <- lists:enumerate(0, Inputs)
    ],
    {ok, erl_llm:new_embedding_response(#{
        model => maps:get(model, Opts),
        embeddings => Embeddings,
        usage => erl_llm:new_usage(#{
            input_tokens => length(Inputs),
            total_tokens => length(Inputs)
        }),
        provider_data => #{fake => #{input => Input, opts => Opts}}
    })}.

outcome(ok, Messages, Opts) ->
    {ok, echo(Messages, Opts)};
outcome({error, Type}, _Messages, _Opts) when is_atom(Type) ->
    {error, failure(Type, #{})};
outcome({error, Type, Metadata}, _Messages, _Opts)
  when is_atom(Type), is_map(Metadata) ->
    {error, failure(Type, Metadata)};
outcome({error, Type, Code, Metadata}, _Messages, _Opts)
  when is_atom(Type), is_integer(Code), is_map(Metadata) ->
    {error, failure(Type, Code, Metadata)};
outcome({raise, Reason}, _Messages, _Opts) ->
    error(Reason).

failure(Type, Metadata) ->
    failure(Type, undefined, Metadata).

failure(Type, Code, Metadata) ->
    erl_llm:new_error(#{
        type => Type,
        code => Code,
        message => <<"scripted failure">>,
        metadata => maps:merge(
            #{source => remote, provider => fake}, Metadata)
    }).

echo(Messages, Opts) ->
    Message = erl_llm:new_message(#{
        role => assistant,
        content => <<"ok">>
    }),
    Output = erl_llm:new_output(#{
        message => Message,
        finish_reason => stop
    }),
    erl_llm:new_response(#{
        outputs => [Output],
        provider_data => #{
            fake => #{messages => Messages, opts => Opts}
        }
    }).
