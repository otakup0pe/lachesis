-module(lachesis_retry).
%% @private

-export([from_options/1, validate/1, allows/2]).
-export_type([policy/0, budget/0]).

-define(DEFAULT_MAX_RETRIES, 2).

-type budget() :: #{max_retries := non_neg_integer(), backoff := map()}.
-type policy() :: never | budget().

-type validation_error() :: max_retries | invalid_budget |
    {backoff, base_above_max | not_a_map |
        {invalid_value, base_ms | max_ms | jitter} | {unknown_option, atom()}}.

-spec from_options(map()) ->
    #{max_retries := term(), backoff := term()}.
from_options(Opts) ->
    #{
        max_retries => maps:get(max_retries, Opts,
            application:get_env(lachesis, max_retries, ?DEFAULT_MAX_RETRIES)),
        backoff => maps:get(backoff, Opts, #{})
    }.

-spec validate(term()) -> ok | {error, validation_error()}.
validate(never) ->
    ok;
validate(#{max_retries := Max, backoff := Backoff})
  when is_integer(Max), Max >= 0 ->
    case erl_llm_backoff:validate(Backoff) of
        ok -> ok;
        {error, Reason} -> {error, {backoff, Reason}}
    end;
validate(#{max_retries := Max}) when not is_integer(Max); Max < 0 ->
    {error, max_retries};
validate(_) ->
    {error, invalid_budget}.

-spec allows(policy(), non_neg_integer()) -> boolean().
allows(never, Attempt) when is_integer(Attempt), Attempt >= 0 ->
    false;
allows(#{max_retries := Max}, Attempt)
  when is_integer(Attempt), Attempt >= 0 ->
    Attempt < Max.
