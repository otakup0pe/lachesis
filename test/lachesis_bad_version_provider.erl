-module(lachesis_bad_version_provider).
-behaviour(erl_llm_backend).

-export([contract_version/0, id/0, capabilities/0, send_chat/2]).

%% Every callback is present so validation reaches the VERSION check
%% rather than stopping at a missing callback. 1 is the superseded
%% contract: a provider compiled against the old behaviour.
contract_version() -> 1.
id() -> bad_version.
capabilities() -> [chat].

send_chat(_Messages, _Opts) ->
    {ok, erl_llm:new_response(#{outputs => []})}.
