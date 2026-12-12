-module(lachesis_profile).

-export([new/1, name/1, provider/1, model/1, options/1]).
-export_type([profile/0, error/0]).

-opaque profile() :: #{
    name := binary(),
    provider := atom(),
    model := binary(),
    options := map()
}.
-type error() ::
    {missing_profile_field, atom()} |
    {invalid_profile_field, atom(), term()} |
    {invalid_profile_options, term()}.

-spec new(map()) -> {ok, profile()} | {error, error()}.
new(Config) when is_map(Config) ->
    Required = [name, provider, model, options],
    case missing_field(Config, Required) of
        none -> validate(Config);
        Field -> {error, {missing_profile_field, Field}}
    end;
new(Other) ->
    {error, {invalid_profile_field, profile, Other}}.

validate(Config) ->
    Validators = [
        {name, fun non_empty_binary/1},
        {provider, fun is_atom/1},
        {model, fun non_empty_binary/1},
        {options, fun is_map/1}
    ],
    case invalid_field(Config, Validators) of
        none -> validate_options(Config);
        {Field, Value} ->
            {error, {invalid_profile_field, Field, Value}}
    end.

validate_options(Config) ->
    Provider = maps:get(provider, Config),
    Model = maps:get(model, Config),
    Options = maps:get(options, Config),
    case lachesis:validate_chat_opts(Options#{
        provider => Provider,
        model => Model
    }) of
        ok ->
            {ok, maps:with([name, provider, model, options], Config)};
        {error, Reason} ->
            {error, {invalid_profile_options, Reason}}
    end.

-spec name(profile()) -> binary().
name(Profile) -> maps:get(name, Profile).

-spec provider(profile()) -> atom().
provider(Profile) -> maps:get(provider, Profile).

-spec model(profile()) -> binary().
model(Profile) -> maps:get(model, Profile).

-spec options(profile()) -> map().
options(Profile) -> maps:get(options, Profile).

missing_field(_Config, []) -> none;
missing_field(Config, [Field | Rest]) ->
    case maps:is_key(Field, Config) of
        true -> missing_field(Config, Rest);
        false -> Field
    end.

invalid_field(_Config, []) -> none;
invalid_field(Config, [{Field, Predicate} | Rest]) ->
    Value = maps:get(Field, Config),
    case Predicate(Value) of
        true -> invalid_field(Config, Rest);
        false -> {Field, Value}
    end.

non_empty_binary(Value) ->
    is_binary(Value) andalso byte_size(Value) > 0.
