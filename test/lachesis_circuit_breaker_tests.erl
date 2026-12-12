-module(lachesis_circuit_breaker_tests).

-include_lib("eunit/include/eunit.hrl").

-export([forward_event/4]).

%% A reset that cannot fire during the run removes the wall clock from
%% the assertions: the breaker still arms its own timer, but the
%% open -> half_open transition is driven by delivering the message
%% directly (see trigger_reset/1).
-define(NO_RESET, 3600000).

%% Likewise for the rolling window: nothing ages out on its own, so the
%% window holds exactly what the test recorded. Age-based pruning is
%% covered directly against prune_window/3 below.
-define(NO_EXPIRY, 3600000).

%% Route ids are per-test on purpose: breakers are processes keyed by
%% route in a registry that lives as long as the application, so a
%% shared id would carry one test's state into the next.
-define(OPTS_ROUTE, breaker_tests_opts_route).
-define(OTHER_OPTS_ROUTE, breaker_tests_other_opts_route).
-define(FALLBACK_ROUTE, breaker_tests_fallback_route).
-define(STALE_ROUTE, breaker_tests_stale_route).
-define(KEYED_ROUTE, breaker_tests_keyed_route).
-define(TELEMETRY_ROUTE, breaker_tests_telemetry_route).

%%====================================================================
%% prune_window/3
%%====================================================================

prune_drops_entries_older_than_min_ts_test() ->
    Q0 = queue:from_list([{100, failure}, {200, failure}, {300, success}]),
    Q1 = lachesis_circuit_breaker:prune_window(Q0, 250, 100),
    ?assertEqual([{300, success}], queue:to_list(Q1)).

prune_keeps_entries_at_min_ts_boundary_test() ->
    %% MinTs is exclusive of older entries -- equal timestamps survive.
    Q0 = queue:from_list([{100, failure}, {200, failure}]),
    Q1 = lachesis_circuit_breaker:prune_window(Q0, 200, 100),
    ?assertEqual([{200, failure}], queue:to_list(Q1)).

prune_caps_size_dropping_oldest_first_test() ->
    Q0 = queue:from_list(
        [{1, success}, {2, failure}, {3, success}, {4, failure}]),
    Q1 = lachesis_circuit_breaker:prune_window(Q0, 0, 2),
    ?assertEqual([{3, success}, {4, failure}], queue:to_list(Q1)).

prune_no_op_when_within_bounds_test() ->
    Q0 = queue:from_list([{100, success}, {200, failure}]),
    Q1 = lachesis_circuit_breaker:prune_window(Q0, 50, 10),
    ?assertEqual(queue:to_list(Q0), queue:to_list(Q1)).

prune_empty_window_test() ->
    Q1 = lachesis_circuit_breaker:prune_window(queue:new(), 0, 10),
    ?assertEqual([], queue:to_list(Q1)).

prune_combined_age_and_size_test() ->
    %% Age alone would leave three entries; the size cap of two wins.
    Q0 = queue:from_list(
        [{100, failure}, {200, failure}, {300, success}, {400, failure}]),
    Q1 = lachesis_circuit_breaker:prune_window(Q0, 150, 2),
    ?assertEqual([{300, success}, {400, failure}], queue:to_list(Q1)).

%%====================================================================
%% failure_ratio_of/1
%%====================================================================

ratio_empty_window_is_zero_test() ->
    ?assertEqual(0.0, lachesis_circuit_breaker:failure_ratio_of(queue:new())).

ratio_all_failures_test() ->
    Q = queue:from_list([{1, failure}, {2, failure}, {3, failure}]),
    ?assertEqual(1.0, lachesis_circuit_breaker:failure_ratio_of(Q)).

ratio_all_successes_test() ->
    Q = queue:from_list([{1, success}, {2, success}]),
    ?assertEqual(0.0, lachesis_circuit_breaker:failure_ratio_of(Q)).

ratio_mixed_outcomes_test() ->
    Q = queue:from_list([
        {1, failure}, {2, success}, {3, failure}, {4, success}, {5, failure}
    ]),
    ?assertEqual(0.6, lachesis_circuit_breaker:failure_ratio_of(Q)).

%%====================================================================
%% should_trip_ratio/4
%%====================================================================

trip_below_min_attempts_does_not_trip_test() ->
    %% A 100% failure rate, but only three samples against a minimum of
    %% five: a route that has barely been used must not trip.
    Q = queue:from_list([{1, failure}, {2, failure}, {3, failure}]),
    ?assertNot(lachesis_circuit_breaker:should_trip_ratio(
        Q, 5, 0.5, queue:len(Q))).

trip_at_exact_ratio_threshold_test() ->
    %% 5 failures of 10 against a threshold of 0.5 -- the comparison
    %% is >=, so the boundary trips.
    Q = queue:from_list([
        {1, failure}, {2, failure}, {3, failure}, {4, failure}, {5, failure},
        {6, success}, {7, success}, {8, success}, {9, success}, {10, success}
    ]),
    ?assert(lachesis_circuit_breaker:should_trip_ratio(
        Q, 5, 0.5, queue:len(Q))).

trip_below_ratio_threshold_test() ->
    Q = queue:from_list([
        {1, failure}, {2, failure}, {3, failure}, {4, failure},
        {5, success}, {6, success}, {7, success}, {8, success},
        {9, success}, {10, success}
    ]),
    ?assertNot(lachesis_circuit_breaker:should_trip_ratio(
        Q, 5, 0.5, queue:len(Q))).

trip_above_ratio_threshold_test() ->
    Q = queue:from_list([
        {1, failure}, {2, failure}, {3, success}, {4, failure}, {5, failure},
        {6, failure}, {7, failure}, {8, failure}, {9, failure}
    ]),
    ?assert(lachesis_circuit_breaker:should_trip_ratio(
        Q, 4, 0.5, queue:len(Q))).

trip_empty_window_does_not_trip_test() ->
    ?assertNot(lachesis_circuit_breaker:should_trip_ratio(
        queue:new(), 5, 0.5, 0)).

%%====================================================================
%% Breaker lifecycle
%%
%% These drive a breaker process directly rather than through a route,
%% so each transition is asserted on its own.
%%====================================================================

opens_on_the_nth_consecutive_failure_test() ->
    Breaker = start_breaker(consecutive_opts(3)),
    ?assertEqual(closed, record_failures(Breaker, 2)),
    ?assertEqual(open, record_failures(Breaker, 1)).

half_open_allows_a_probe_test() ->
    Breaker = start_breaker(consecutive_opts(3)),
    ?assertEqual(open, record_failures(Breaker, 3)),
    ?assertEqual(half_open, trigger_reset(Breaker)),
    ?assertEqual(ok, lachesis_circuit_breaker:allow(Breaker)).

a_successful_probe_closes_the_breaker_test() ->
    Breaker = start_breaker(consecutive_opts(3)),
    ?assertEqual(open, record_failures(Breaker, 3)),
    ?assertEqual(half_open, trigger_reset(Breaker)),
    ?assertEqual(closed, record_success(Breaker)).

a_failed_probe_reopens_the_breaker_test() ->
    Breaker = start_breaker(consecutive_opts(3)),
    ?assertEqual(open, record_failures(Breaker, 3)),
    ?assertEqual(half_open, trigger_reset(Breaker)),
    ?assertEqual(open, record_failures(Breaker, 1)).

a_breaker_without_a_model_reports_undefined_test() ->
    Breaker = start_breaker(consecutive_opts(3)),
    ?assertEqual(undefined, lachesis_circuit_breaker:model(Breaker)).

a_breaker_without_an_op_reports_undefined_test() ->
    Breaker = start_breaker(consecutive_opts(3)),
    ?assertEqual(undefined, lachesis_circuit_breaker:op(Breaker)).

%%====================================================================
%% Ratio accounting
%%
%% Any success resets a consecutive-failure count, so a route that is
%% failing most of the time but not every time never trips one. These
%% pin the ratio-over-window alternative that does.
%%====================================================================

ratio_trips_on_bursty_failures_with_interleaved_successes_test() ->
    Breaker = start_breaker(ratio_opts()),
    record_failures(Breaker, 4),
    record_success(Breaker),
    %% 8 failures of 9 recorded outcomes, past the 0.5 threshold.
    ?assertEqual(open, record_failures(Breaker, 4)).

a_consecutive_threshold_survives_interleaved_successes_test() ->
    %% The same outcome sequence against a consecutive count of 5: the
    %% longest unbroken run is 4, so it never trips. This contrast is
    %% what makes the ratio mode worth configuring.
    Breaker = start_breaker(consecutive_opts(5)),
    record_failures(Breaker, 4),
    record_success(Breaker),
    ?assertEqual(closed, record_failures(Breaker, 4)).

ratio_min_attempts_gates_the_trip_test() ->
    Breaker = start_breaker(ratio_opts()),
    ?assertEqual(closed, record_failures(Breaker, 3)),
    ?assertEqual(open, record_failures(Breaker, 1)).

ratio_window_is_cleared_when_the_breaker_recovers_test() ->
    Breaker = start_breaker(ratio_opts()),
    ?assertEqual(open, record_failures(Breaker, 4)),
    ?assertEqual(half_open, trigger_reset(Breaker)),
    ?assertEqual(closed, record_success(Breaker)),
    %% Three failures are one short of the minimum sample size. A
    %% window still holding the burst that tripped it would already be
    %% over that minimum and trip again immediately.
    ?assertEqual(closed, record_failures(Breaker, 3)).

ratio_window_is_clean_after_a_failed_probe_test() ->
    Breaker = start_breaker(ratio_opts()),
    ?assertEqual(open, record_failures(Breaker, 4)),
    ?assertEqual(half_open, trigger_reset(Breaker)),
    ?assertEqual(open, record_failures(Breaker, 1)),
    ?assertEqual(half_open, trigger_reset(Breaker)),
    ?assertEqual(closed, record_success(Breaker)),
    ?assertEqual(closed, record_failures(Breaker, 3)).

%%====================================================================
%% Configured options
%%
%% breaker_opts/3 and route_opts/1 fold a list of maps, and the two
%% merge arguments are easy to write the wrong way round -- a backwards
%% merge still returns a perfectly valid map, so only an assertion on
%% precedence catches it.
%%====================================================================

breaker_options_test_() ->
    {setup,
     fun save_breaker_env/0,
     fun restore_breaker_env/1,
     fun(_) -> [
         ?_test(route_opts_default_to_a_ratio_not_a_count()),
         ?_test(route_opts_take_a_configured_ratio()),
         ?_test(route_opts_take_a_configured_window()),
         ?_test(route_opts_outrank_the_top_level()),
         ?_test(route_opts_drop_the_per_route_model_and_op_maps()),
         ?_test(route_opts_clear_the_consecutive_threshold()),
         ?_test(route_opts_are_scoped_by_route()),
         ?_test(breaker_opts_fall_back_to_the_defaults()),
         ?_test(breaker_opts_per_model_outranks_the_default()),
         ?_test(breaker_opts_per_op_outranks_per_model()),
         ?_test(breaker_opts_model_and_op_outranks_per_op()),
         ?_test(breaker_opts_compose_distinct_keys()),
         ?_test(breaker_opts_per_op_outranks_route_and_model())
     ] end}.

%% A route breaker sees every model on the route, so one unhealthy
%% model among many healthy ones leaves it a long way short of a
%% consecutive-failure count. Its default has to be a ratio.
route_opts_default_to_a_ratio_not_a_count() ->
    set_breaker_env(lachesis_defaults:circuit_breaker_opts()),
    Opts = lachesis_circuit_breaker_sup:route_opts(?OPTS_ROUTE),
    Defaults = lachesis_defaults:route_circuit_breaker_opts(),
    ?assert(is_float(maps:get(failure_ratio, Opts))),
    ?assertEqual(maps:get(failure_ratio, Defaults),
                 maps:get(failure_ratio, Opts)),
    ?assertEqual(maps:get(window_max_ms, Defaults),
                 maps:get(window_max_ms, Opts)),
    ?assertEqual(maps:get(min_attempts, Defaults),
                 maps:get(min_attempts, Opts)).

route_opts_take_a_configured_ratio() ->
    set_breaker_env(#{failure_threshold => 5, reset_timeout => 30000,
                      route => #{failure_ratio => 0.6}}),
    Opts = lachesis_circuit_breaker_sup:route_opts(?OPTS_ROUTE),
    ?assertEqual(0.6, maps:get(failure_ratio, Opts)).

route_opts_take_a_configured_window() ->
    set_breaker_env(#{failure_threshold => 5, reset_timeout => 30000,
                      route => #{window_max_ms => 900000,
                                 min_attempts => 25}}),
    Opts = lachesis_circuit_breaker_sup:route_opts(?OPTS_ROUTE),
    ?assertEqual(900000, maps:get(window_max_ms, Opts)),
    ?assertEqual(25, maps:get(min_attempts, Opts)).

route_opts_outrank_the_top_level() ->
    set_breaker_env(#{reset_timeout => 30000,
                      route => #{reset_timeout => 120000}}),
    Opts = lachesis_circuit_breaker_sup:route_opts(?OPTS_ROUTE),
    ?assertEqual(120000, maps:get(reset_timeout, Opts)).

%% A route breaker is not scoped to a model or an op, so inheriting
%% those sub-maps would hand its init a key it cannot interpret.
route_opts_drop_the_per_route_model_and_op_maps() ->
    set_breaker_env(#{failure_threshold => 5, reset_timeout => 30000,
                      per_route => #{?OPTS_ROUTE => #{reset_timeout => 10}},
                      per_model => #{<<"m">> => #{failure_threshold => 2}},
                      per_op => #{some_op => #{failure_threshold => 3}},
                      route => #{failure_ratio => 0.8}}),
    Opts = lachesis_circuit_breaker_sup:route_opts(?OPTS_ROUTE),
    ?assertNot(maps:is_key(per_route, Opts)),
    ?assertNot(maps:is_key(per_model, Opts)),
    ?assertNot(maps:is_key(per_op, Opts)),
    ?assertNot(maps:is_key(route, Opts)).

%% The breaker picks its trip rule by testing failure_ratio for
%% undefined first, so a threshold left alongside a ratio would make
%% the two clauses ambiguous at the point of use.
route_opts_clear_the_consecutive_threshold() ->
    set_breaker_env(#{failure_threshold => 5, reset_timeout => 30000,
                      route => #{failure_ratio => 0.8}}),
    Opts = lachesis_circuit_breaker_sup:route_opts(?OPTS_ROUTE),
    ?assertEqual(undefined, maps:get(failure_threshold, Opts, undefined)).

route_opts_are_scoped_by_route() ->
    set_breaker_env(
        #{route => #{failure_ratio => 0.7, reset_timeout => 30000},
          per_route => #{
              ?OPTS_ROUTE => #{failure_ratio => 0.5,
                               reset_timeout => 120000},
              ?OTHER_OPTS_ROUTE => #{reset_timeout => 60000}}}),
    Scoped = lachesis_circuit_breaker_sup:route_opts(?OPTS_ROUTE),
    Other = lachesis_circuit_breaker_sup:route_opts(?OTHER_OPTS_ROUTE),
    ?assertEqual(0.5, maps:get(failure_ratio, Scoped)),
    ?assertEqual(120000, maps:get(reset_timeout, Scoped)),
    ?assertEqual(0.7, maps:get(failure_ratio, Other)),
    ?assertEqual(60000, maps:get(reset_timeout, Other)).

breaker_opts_fall_back_to_the_defaults() ->
    set_breaker_env(#{failure_threshold => 5, reset_timeout => 30000}),
    Opts = lachesis_circuit_breaker_sup:breaker_opts(
        ?OPTS_ROUTE, <<"any">>, any_op),
    ?assertEqual(5, maps:get(failure_threshold, Opts)),
    ?assertEqual(30000, maps:get(reset_timeout, Opts)).

breaker_opts_per_model_outranks_the_default() ->
    set_breaker_env(#{failure_threshold => 5, reset_timeout => 30000,
                      per_model => #{<<"hot-model">> =>
                                         #{failure_threshold => 3}}}),
    Opts = lachesis_circuit_breaker_sup:breaker_opts(
        ?OPTS_ROUTE, <<"hot-model">>, any_op),
    ?assertEqual(3, maps:get(failure_threshold, Opts)),
    ?assertEqual(30000, maps:get(reset_timeout, Opts)).

breaker_opts_per_op_outranks_per_model() ->
    set_breaker_env(#{failure_threshold => 5, reset_timeout => 30000,
                      per_model => #{<<"hot-model">> =>
                                         #{failure_threshold => 10}},
                      per_op => #{summarise => #{failure_threshold => 2}}}),
    Opts = lachesis_circuit_breaker_sup:breaker_opts(
        ?OPTS_ROUTE, <<"hot-model">>, summarise),
    ?assertEqual(2, maps:get(failure_threshold, Opts)).

breaker_opts_model_and_op_outranks_per_op() ->
    set_breaker_env(#{failure_threshold => 5,
                      per_op => #{summarise => #{failure_threshold => 3},
                                  {<<"hot-model">>, summarise} =>
                                      #{failure_threshold => 1}}}),
    Opts = lachesis_circuit_breaker_sup:breaker_opts(
        ?OPTS_ROUTE, <<"hot-model">>, summarise),
    ?assertEqual(1, maps:get(failure_threshold, Opts)).

breaker_opts_compose_distinct_keys() ->
    set_breaker_env(#{failure_threshold => 5, reset_timeout => 30000,
                      per_op => #{summarise => #{failure_ratio => 0.5,
                                                 window_max_ms => 60000,
                                                 min_attempts => 4}}}),
    Opts = lachesis_circuit_breaker_sup:breaker_opts(
        ?OPTS_ROUTE, <<"any">>, summarise),
    ?assertEqual(5, maps:get(failure_threshold, Opts)),
    ?assertEqual(30000, maps:get(reset_timeout, Opts)),
    ?assertEqual(0.5, maps:get(failure_ratio, Opts)),
    ?assertEqual(60000, maps:get(window_max_ms, Opts)),
    ?assertEqual(4, maps:get(min_attempts, Opts)).

breaker_opts_per_op_outranks_route_and_model() ->
    set_breaker_env(#{failure_threshold => 5,
                      per_route => #{?OPTS_ROUTE =>
                                         #{failure_threshold => 4}},
                      per_model => #{<<"hot-model">> =>
                                         #{failure_threshold => 3}},
                      per_op => #{summarise => #{failure_threshold => 2}}}),
    Opts = lachesis_circuit_breaker_sup:breaker_opts(
        ?OPTS_ROUTE, <<"hot-model">>, summarise),
    ?assertEqual(2, maps:get(failure_threshold, Opts)).

%%====================================================================
%% Registry
%%====================================================================

registry_test_() ->
    {setup,
     fun setup_app/0,
     fun teardown_app/1,
     fun(_) -> [
         ?_test(a_request_without_a_model_uses_the_route_breaker()),
         ?_test(a_dead_breaker_is_replaced_on_the_next_ensure()),
         ?_test(model_and_op_key_separate_breakers())
     ] end}.

%% Not every call names a model -- a credits or key-info lookup has
%% none -- and those still belong to the route's own breaker rather
%% than getting one of their own.
a_request_without_a_model_uses_the_route_breaker() ->
    RouteBreaker = lachesis_circuit_breaker_sup:ensure_route(?FALLBACK_ROUTE),
    ?assert(is_pid(RouteBreaker)),
    ?assertEqual(
        RouteBreaker,
        lachesis_circuit_breaker_sup:ensure(?FALLBACK_ROUTE, undefined, chat)).

%% The registry caches a pid, so a breaker that has exited leaves an
%% entry pointing at nothing. The next caller must still get a live
%% breaker rather than the corpse.
a_dead_breaker_is_replaced_on_the_next_ensure() ->
    First = lachesis_circuit_breaker_sup:ensure(
        ?STALE_ROUTE, <<"model">>, chat),
    ?assert(is_pid(First)),
    ok = gen_server:stop(First),
    Second = lachesis_circuit_breaker_sup:ensure(
        ?STALE_ROUTE, <<"model">>, chat),
    ?assert(is_pid(Second)),
    ?assertNotEqual(First, Second),
    ?assertEqual(closed, lachesis_circuit_breaker:state(Second)).

%% Two operations against one model fail for different reasons -- a
%% long summarisation times out where a short classification does not
%% -- so one going bad must not stop the other.
model_and_op_key_separate_breakers() ->
    Summarise = lachesis_circuit_breaker_sup:ensure(
        ?KEYED_ROUTE, <<"big-model">>, summarise),
    Classify = lachesis_circuit_breaker_sup:ensure(
        ?KEYED_ROUTE, <<"big-model">>, classify),
    OtherModel = lachesis_circuit_breaker_sup:ensure(
        ?KEYED_ROUTE, <<"small-model">>, summarise),
    ?assertNotEqual(Summarise, Classify),
    ?assertNotEqual(Summarise, OtherModel),
    ?assertNotEqual(Classify, OtherModel),
    ?assertEqual(open, record_failures(Summarise, 3)),
    ?assertEqual(closed, lachesis_circuit_breaker:state(Classify)),
    ?assertEqual(closed, lachesis_circuit_breaker:state(OtherModel)).

%%====================================================================
%% Telemetry
%%
%% A state change is only actionable if the handler can tell which
%% route, model and operation it belongs to.
%%====================================================================

%% The handler sends to whichever process attached it, and eunit runs a
%% fixture's setup in a different process from the tests it wraps, so
%% each of these attaches for itself rather than sharing one.
a_state_change_names_the_route_and_model_test() ->
    Ref = attach_state_change_handler(),
    try
        Breaker = start_breaker(
            (consecutive_opts(2))#{route => ?TELEMETRY_ROUTE,
                                   model => <<"test/model-a">>}),
        ?assertEqual(open, record_failures(Breaker, 2)),
        ?assertMatch(
            #{from := closed, to := open,
              route := ?TELEMETRY_ROUTE, model := <<"test/model-a">>},
            next_event(Ref)),
        ?assertEqual(half_open, trigger_reset(Breaker)),
        ?assertMatch(
            #{from := open, to := half_open, model := <<"test/model-a">>},
            next_event(Ref))
    after
        detach_state_change_handler(Ref)
    end.

a_state_change_names_the_op_test() ->
    Ref = attach_state_change_handler(),
    try
        Breaker = start_breaker(
            (consecutive_opts(2))#{route => ?TELEMETRY_ROUTE,
                                   model => <<"test/model-a">>,
                                   op => summarise}),
        ?assertEqual(open, record_failures(Breaker, 2)),
        ?assertMatch(
            #{from := closed, to := open,
              model := <<"test/model-a">>, op := summarise},
            next_event(Ref))
    after
        detach_state_change_handler(Ref)
    end.

forward_event(_Event, _Measurements, Metadata, {Pid, Ref}) ->
    Pid ! {Ref, Metadata},
    ok.

%%====================================================================
%% Helpers
%%====================================================================

consecutive_opts(Threshold) ->
    #{failure_threshold => Threshold, reset_timeout => ?NO_RESET}.

ratio_opts() ->
    #{failure_ratio => 0.5,
      min_attempts => 4,
      window_max_ms => ?NO_EXPIRY,
      window_max_size => 50,
      reset_timeout => ?NO_RESET}.

start_breaker(Opts) ->
    {ok, Breaker} = lachesis_circuit_breaker:start_link(Opts),
    Breaker.

%% Outcomes are casts, so each of these ends with a call: the call is
%% ordered behind the casts on the breaker's mailbox, and its reply is
%% the state after every outcome has been accounted for. Nothing here
%% waits on elapsed time.
record_failures(Breaker, Count) ->
    lists:foreach(
        fun(_) -> lachesis_circuit_breaker:record_failure(Breaker) end,
        lists:seq(1, Count)),
    lachesis_circuit_breaker:state(Breaker).

record_success(Breaker) ->
    lachesis_circuit_breaker:record_success(Breaker),
    lachesis_circuit_breaker:state(Breaker).

%% The breaker arms its reset with erlang:send_after/3. Tests configure
%% a reset far beyond the run and deliver the message themselves, so
%% the transition is ordered against the preceding outcomes rather than
%% against the clock.
trigger_reset(Breaker) ->
    Breaker ! reset_timeout,
    lachesis_circuit_breaker:state(Breaker).

save_breaker_env() ->
    application:get_env(lachesis, circuit_breaker_opts).

restore_breaker_env(undefined) ->
    application:unset_env(lachesis, circuit_breaker_opts);
restore_breaker_env({ok, Opts}) ->
    application:set_env(lachesis, circuit_breaker_opts, Opts).

set_breaker_env(Opts) ->
    application:set_env(lachesis, circuit_breaker_opts, Opts).

setup_app() ->
    application:set_env(
        lachesis, circuit_breaker_opts,
        #{failure_threshold => 3, reset_timeout => ?NO_RESET}),
    {ok, Apps} = application:ensure_all_started(lachesis),
    Apps.

teardown_app(Apps) ->
    lists:foreach(fun application:stop/1, lists:reverse(Apps)),
    application:unset_env(lachesis, circuit_breaker_opts).

%% lachesis_telemetry decides once whether telemetry is present and
%% caches the answer. Starting the application does not load the
%% telemetry module, so the cache is dropped only after attaching --
%% that call loads it, and the next emit re-evaluates to enabled.
attach_state_change_handler() ->
    {ok, _} = application:ensure_all_started(telemetry),
    Ref = make_ref(),
    ok = telemetry:attach(
        {?MODULE, Ref},
        [lachesis, circuit_breaker, state_change],
        fun ?MODULE:forward_event/4,
        {self(), Ref}),
    _ = persistent_term:erase({lachesis_telemetry, enabled}),
    Ref.

detach_state_change_handler(Ref) ->
    ok = telemetry:detach({?MODULE, Ref}),
    _ = persistent_term:erase({lachesis_telemetry, enabled}),
    ok.

%% The handler runs inside the breaker, so a state read that has
%% already returned means the event has already been sent here. There
%% is nothing outstanding and nothing to wait for.
next_event(Ref) ->
    receive
        {Ref, Metadata} -> Metadata
    after 0 ->
        error({no_state_change_event, Ref})
    end.
