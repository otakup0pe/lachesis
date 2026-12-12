-module(lachesis_backoff).
%% @private

-export([delay/3]).

-spec delay(lachesis_retry:budget(), erl_llm:error(), non_neg_integer()) ->
    non_neg_integer().
delay(#{backoff := Backoff}, Error, Attempt) ->
    erl_llm_retry:delay(Error, #{attempt => Attempt, backoff => Backoff}).
