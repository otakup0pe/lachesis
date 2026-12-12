-module(lachesis_circuit_breaker).
%% @private

-behaviour(gen_server).

-export([start_link/1, start_link/2]).
-export([allow/1, state/1, route/1, model/1, op/1, info/1, set_opts/2]).
-export([record_success/1, record_failure/1, hold_open/2, release/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-type cb_state() :: closed | open | half_open | held_open.
-type info() :: #{
    state := cb_state(),
    failure_count := non_neg_integer(),
    failure_threshold := pos_integer() | undefined,
    failure_ratio := float() | undefined,
    min_attempts := pos_integer(),
    window_max_ms := pos_integer(),
    window_max_size := pos_integer(),
    window_size := non_neg_integer(),
    reset_timeout := pos_integer(),
    held_reason := term(),
    route := atom() | undefined,
    model := binary() | undefined,
    op := atom() | undefined
}.
-export_type([cb_state/0, info/0]).

-ifdef(TEST).
-export([prune_window/3, should_trip_ratio/4, failure_ratio_of/1]).
-endif.

-record(state, {
    cb_state :: closed | open | half_open | held_open,
    failure_count :: non_neg_integer(),
    failure_threshold :: pos_integer() | undefined,
    window :: queue:queue({integer(), success | failure}),
    window_max_ms :: pos_integer(),
    window_max_size :: pos_integer(),
    min_attempts :: pos_integer(),
    failure_ratio :: float() | undefined,
    reset_timeout :: pos_integer(),
    timer_ref :: reference() | undefined,
    held_reason :: term() | undefined,
    route :: atom() | undefined,
    model :: binary() | undefined,
    op :: atom() | undefined
}).

start_link(Opts) ->
    gen_server:start_link(?MODULE, Opts, []).

start_link(Name, Opts) ->
    gen_server:start_link({local, Name}, ?MODULE, Opts, []).

-spec allow(pid() | atom()) ->
    ok | {error, circuit_open | {circuit_held, term()}}.
allow(Server) ->
    gen_server:call(Server, allow).

-spec state(pid() | atom()) -> closed | open | half_open | held_open.
state(Server) ->
    gen_server:call(Server, state).

-spec route(pid() | atom()) -> atom() | undefined.
route(Server) ->
    gen_server:call(Server, route).

-spec model(pid() | atom()) -> binary() | undefined.
model(Server) ->
    gen_server:call(Server, model).

-spec op(pid() | atom()) -> atom() | undefined.
op(Server) ->
    gen_server:call(Server, op).

-spec info(pid() | atom()) -> info().
info(Server) ->
    gen_server:call(Server, info).

%% Changes what the NEXT recorded outcome decides. Thresholds are never
%% applied retroactively: a breaker already open stays open until its
%% reset timer fires, and lowering a threshold below the failures
%% already counted does not trip it until the next failure arrives. The
%% recorded window and failure count survive, so this is the knob to
%% turn when an operator wants different sensitivity without discarding
%% what the route has learned; {@link release/1} clears a held-open
%% route and `lachesis:reset_route/1' discards the accounting.
-spec set_opts(pid() | atom(), map()) -> ok.
set_opts(Server, Opts) when is_map(Opts) ->
    gen_server:call(Server, {set_opts, Opts}).

-spec record_success(pid() | atom()) -> ok.
record_success(Server) ->
    gen_server:cast(Server, success).

-spec record_failure(pid() | atom()) -> ok.
record_failure(Server) ->
    gen_server:cast(Server, failure).

-spec hold_open(pid() | atom(), term()) -> ok.
hold_open(Server, Reason) ->
    gen_server:call(Server, {hold_open, Reason}).

-spec release(pid() | atom()) -> ok.
release(Server) ->
    gen_server:call(Server, release).

init(Opts) ->
    {ok, #state{
        cb_state = closed,
        failure_count = 0,
        failure_threshold = maps:get(failure_threshold, Opts, 5),
        window = queue:new(),
        window_max_ms = maps:get(window_max_ms, Opts, 60000),
        window_max_size = maps:get(window_max_size, Opts, 50),
        min_attempts = maps:get(min_attempts, Opts, 5),
        failure_ratio = maps:get(failure_ratio, Opts, undefined),
        reset_timeout = maps:get(reset_timeout, Opts, 30000),
        timer_ref = undefined,
        held_reason = undefined,
        route = maps:get(route, Opts, undefined),
        model = maps:get(model, Opts, undefined),
        op = maps:get(op, Opts, undefined)
    }}.

handle_call(allow, _From, #state{cb_state = closed} = State) ->
    {reply, ok, State};
handle_call(allow, _From, #state{cb_state = half_open} = State) ->
    {reply, ok, State};
handle_call(allow, _From, #state{cb_state = open} = State) ->
    {reply, {error, circuit_open}, State};
handle_call(allow, _From,
            #state{cb_state = held_open, held_reason = Reason} = State) ->
    {reply, {error, {circuit_held, Reason}}, State};
handle_call({hold_open, Reason}, _From,
            #state{cb_state = held_open} = State) ->
    {reply, ok, State#state{held_reason = Reason}};
handle_call({hold_open, Reason}, _From, State) ->
    emit_transition(State#state.cb_state, held_open, State),
    cancel_timer(State#state.timer_ref),
    {reply, ok, State#state{
        cb_state = held_open,
        timer_ref = undefined,
        held_reason = Reason
    }};
handle_call(release, _From, #state{cb_state = held_open} = State) ->
    emit_transition(held_open, closed, State),
    {reply, ok, State#state{
        cb_state = closed,
        failure_count = 0,
        window = queue:new(),
        held_reason = undefined
    }};
handle_call(release, _From, State) ->
    {reply, ok, State};
handle_call(state, _From, #state{cb_state = CbState} = State) ->
    {reply, CbState, State};
handle_call(route, _From, #state{route = Route} = State) ->
    {reply, Route, State};
handle_call(model, _From, #state{model = Model} = State) ->
    {reply, Model, State};
handle_call(op, _From, #state{op = Op} = State) ->
    {reply, Op, State};
handle_call(info, _From, State) ->
    {reply, info_of(State), State};
handle_call({set_opts, Opts}, _From, State) ->
    {reply, ok, reconfigure(Opts, State)};
handle_call(Request, _From, State) ->
    logger:warning("lachesis_circuit_breaker: unexpected call ~p",
                   [Request]),
    {reply, {error, unknown}, State}.

handle_cast(success, #state{cb_state = half_open} = State) ->
    emit_transition(half_open, closed, State),
    {noreply, State#state{cb_state = closed,
                          failure_count = 0,
                          window = queue:new(),
                          timer_ref = undefined}};
handle_cast(success, #state{cb_state = closed} = State) ->
    {noreply, record_outcome(success, State)};
handle_cast(success, State) ->
    {noreply, State};
handle_cast(failure, #state{cb_state = half_open} = State) ->
    emit_transition(half_open, open, State),
    cancel_timer(State#state.timer_ref),
    TimerRef = erlang:send_after(State#state.reset_timeout, self(),
                                 reset_timeout),
    {noreply, State#state{cb_state = open, timer_ref = TimerRef}};
handle_cast(failure, #state{cb_state = closed} = State) ->
    State1 = record_outcome(failure, State),
    case should_trip(State1) of
        true ->
            emit_transition(closed, open, State1),
            cancel_timer(State1#state.timer_ref),
            TimerRef = erlang:send_after(State1#state.reset_timeout, self(),
                                         reset_timeout),
            {noreply, State1#state{cb_state = open,
                                   window = queue:new(),
                                   timer_ref = TimerRef}};
        false ->
            {noreply, State1}
    end;
handle_cast(failure, State) ->
    {noreply, State};
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(reset_timeout, #state{cb_state = open} = State) ->
    emit_transition(open, half_open, State),
    {noreply, State#state{cb_state = half_open, timer_ref = undefined}};
handle_info(reset_timeout, State) ->
    {noreply, State};
handle_info(Info, State) ->
    logger:warning("lachesis_circuit_breaker: unexpected info ~p",
                   [Info]),
    {noreply, State}.

info_of(#state{} = State) ->
    #{
        state => State#state.cb_state,
        failure_count => State#state.failure_count,
        failure_threshold => State#state.failure_threshold,
        failure_ratio => State#state.failure_ratio,
        min_attempts => State#state.min_attempts,
        window_max_ms => State#state.window_max_ms,
        window_max_size => State#state.window_max_size,
        window_size => queue:len(State#state.window),
        reset_timeout => State#state.reset_timeout,
        held_reason => State#state.held_reason,
        route => State#state.route,
        model => State#state.model,
        op => State#state.op
    }.

%% A reset timeout already counting down keeps its old deadline: the
%% new one applies to the next trip.
reconfigure(Opts, #state{} = State) ->
    State#state{
        failure_threshold = maps:get(
            failure_threshold, Opts, State#state.failure_threshold),
        failure_ratio = maps:get(
            failure_ratio, Opts, State#state.failure_ratio),
        min_attempts = maps:get(
            min_attempts, Opts, State#state.min_attempts),
        window_max_ms = maps:get(
            window_max_ms, Opts, State#state.window_max_ms),
        window_max_size = maps:get(
            window_max_size, Opts, State#state.window_max_size),
        reset_timeout = maps:get(
            reset_timeout, Opts, State#state.reset_timeout)
    }.

record_outcome(Outcome, #state{window = W,
                               window_max_ms = MaxMs,
                               window_max_size = MaxSize,
                               failure_count = FC} = State) ->
    Now = erlang:monotonic_time(millisecond),
    W1 = queue:in({Now, Outcome}, W),
    W2 = prune_window(W1, Now - MaxMs, MaxSize),
    NewFC = case Outcome of
        success -> 0;
        failure -> FC + 1
    end,
    State#state{window = W2, failure_count = NewFC}.

prune_window(Q, MinTs, MaxSize) ->
    cap_size(drop_older_than(Q, MinTs), MaxSize).

drop_older_than(Q, MinTs) ->
    case queue:peek(Q) of
        {value, {Ts, _}} when Ts < MinTs ->
            drop_older_than(queue:drop(Q), MinTs);
        _ ->
            Q
    end.

cap_size(Q, MaxSize) ->
    case queue:len(Q) > MaxSize of
        true -> cap_size(queue:drop(Q), MaxSize);
        false -> Q
    end.

should_trip(#state{failure_ratio = undefined,
                   failure_count = FC,
                   failure_threshold = FT}) when is_integer(FT), FT > 0 ->
    FC >= FT;
should_trip(#state{failure_ratio = Ratio,
                   min_attempts = Min,
                   window = W}) when is_float(Ratio); is_integer(Ratio) ->
    should_trip_ratio(W, Min, Ratio, queue:len(W));
should_trip(_) ->
    false.

should_trip_ratio(_W, Min, _Ratio, Total) when Total < Min ->
    false;
should_trip_ratio(W, _Min, Ratio, Total) ->
    failure_ratio_of(W, Total) >= Ratio.

failure_ratio_of(_W, 0) ->
    0.0;
failure_ratio_of(W, Total) ->
    Failures = lists:foldl(
        fun({_, failure}, Acc) -> Acc + 1;
           ({_, success}, Acc) -> Acc end,
        0, queue:to_list(W)),
    Failures / Total.

-ifdef(TEST).
failure_ratio_of(W) ->
    failure_ratio_of(W, queue:len(W)).
-endif.

emit_transition(From, To,
                #state{route = Route, model = Model, op = Op}) ->
    lachesis_telemetry:event(
        [lachesis, circuit_breaker, state_change],
        #{},
        #{from => From, to => To, route => Route,
          model => Model, op => Op}).

cancel_timer(undefined) -> ok;
cancel_timer(Ref) ->
    _ = erlang:cancel_timer(Ref),
    receive reset_timeout -> ok after 0 -> ok end.
