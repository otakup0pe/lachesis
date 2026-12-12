-module(lachesis_missing_embedding_backend).
-behaviour(erl_llm_backend).

-export([contract_version/0, id/0, capabilities/0, send_chat/2]).

contract_version() -> 2.
id() -> missing_embedding.
capabilities() -> [chat, embeddings].
send_chat(_Messages, _Opts) ->
    {ok, erl_llm:new_response(#{outputs => []})}.
