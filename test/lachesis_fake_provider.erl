-module(lachesis_fake_provider).
-behaviour(erl_llm_backend).

-export([contract_version/0, id/0, capabilities/0, send_chat/2]).

contract_version() -> 2.
id() -> anthropic.
capabilities() -> [chat, tools, structured_output].

-spec send_chat([erl_llm:message()], map()) -> {ok, erl_llm:response()}.
send_chat(Messages, Opts) ->
    Message = erl_llm:new_message(#{
        role => assistant,
        content => <<"ok">>
    }),
    Output = erl_llm:new_output(#{
        message => Message,
        finish_reason => stop
    }),
    {ok, erl_llm:new_response(#{
        outputs => [Output],
        provider_data => #{
            anthropic => #{messages => Messages, opts => Opts}
        }
    })}.
