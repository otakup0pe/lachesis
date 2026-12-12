-module(lachesis_telemetry).

-export([span/3, event/2, event/3]).

-spec span([atom()], map(), fun()) -> term().
span(EventPrefix, Metadata, Fun) ->
    case is_enabled() of
        true -> telemetry:span(EventPrefix, Metadata, Fun);
        false ->
            {Result, _} = Fun(),
            Result
    end.

-spec event([atom()], map()) -> ok.
event(EventName, Measurements) ->
    event(EventName, Measurements, #{}).

-spec event([atom()], map(), map()) -> ok.
event(EventName, Measurements, Metadata) ->
    case is_enabled() of
        true -> telemetry:execute(EventName, Measurements, Metadata);
        false -> ok
    end.

is_enabled() ->
    case persistent_term:get({?MODULE, enabled}, not_cached) of
        not_cached ->
            Result = code:is_loaded(telemetry) =/= false,
            persistent_term:put({?MODULE, enabled}, Result),
            Result;
        Cached ->
            Cached
    end.
