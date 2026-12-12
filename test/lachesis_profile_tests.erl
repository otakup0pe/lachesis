-module(lachesis_profile_tests).

-include_lib("eunit/include/eunit.hrl").

profile_test_() ->
    {setup,
     fun() ->
         {ok, _} = application:ensure_all_started(lachesis),
         ok = lachesis:register_backend(fake, lachesis_fake_backend)
     end,
     fun(_) ->
         ok = lachesis:unregister_backend(fake),
         application:stop(lachesis)
     end,
     fun(_) -> [
         ?_test(valid_profile_is_opaque_and_validated()),
         ?_test(provider_option_rejection_is_attributable()),
         ?_test(missing_profile_field_is_rejected())
     ] end}.

valid_profile_is_opaque_and_validated() ->
    {ok, Profile} = lachesis:profile(profile_config(accepted)),
    ?assertEqual(<<"fake-accepted">>, lachesis:profile_name(Profile)),
    ?assertEqual(fake, lachesis:profile_provider(Profile)),
    ?assertEqual(<<"fake/model">>, lachesis:profile_model(Profile)),
    ?assertEqual(
        #{profile_option => accepted},
        lachesis:profile_options(Profile)).

provider_option_rejection_is_attributable() ->
    ?assertEqual(
        {error, {invalid_profile_options,
                 {unsupported_parameter, profile_option}}},
        lachesis:profile(profile_config(rejected))).

missing_profile_field_is_rejected() ->
    ?assertEqual(
        {error, {missing_profile_field, model}},
        lachesis:profile(maps:remove(model, profile_config(accepted)))).

profile_config(ProfileOption) ->
    #{
        name => <<"fake-accepted">>,
        provider => fake,
        model => <<"fake/model">>,
        options => #{profile_option => ProfileOption}
    }.
