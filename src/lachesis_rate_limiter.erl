-module(lachesis_rate_limiter).
%% @private

%% @doc Local token-bucket rate limiter for outbound API requests.
%%
%% Starts with `max_tokens' tokens. Each {@link acquire/1} call consumes
%% one token (or `Count' tokens via {@link acquire/2}). When the bucket
%% is empty, acquire returns `{error, rate_limited}'.
%%
%% Every `refill_interval' milliseconds the bucket is refilled to
%% `max_tokens', regardless of how many tokens remain.
%%
%% Defaults (overridable via the opts map passed to {@link start_link/1},
%% or via `lachesis' application env):
%% <ul>
%%   <li>`max_tokens' -- 10</li>
%%   <li>`refill_interval' -- 1000 ms</li>
%% </ul>

-behaviour(gen_server).

-export([start_link/1, start_link/2]).
-export([acquire/1, acquire/2, available/1, info/1, set_opts/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-type info() :: #{
    max_tokens := pos_integer(),
    tokens := non_neg_integer(),
    refill_interval := pos_integer()
}.
-export_type([info/0]).

-record(state, {
    max_tokens :: pos_integer(),
    tokens :: non_neg_integer(),
    refill_interval :: pos_integer(),
    timer_ref :: reference() | undefined
}).

start_link(Opts) ->
    gen_server:start_link(?MODULE, Opts, []).

start_link(Name, Opts) ->
    gen_server:start_link({local, Name}, ?MODULE, Opts, []).

-spec acquire(pid() | atom()) -> ok | {error, rate_limited}.
acquire(Pid) ->
    acquire(Pid, 1).

-spec acquire(pid() | atom(), pos_integer()) -> ok | {error, rate_limited}.
acquire(Pid, Count) ->
    gen_server:call(Pid, {acquire, Count}).

-spec available(pid() | atom()) -> non_neg_integer().
available(Pid) ->
    gen_server:call(Pid, available).

-spec info(pid() | atom()) -> info().
info(Pid) ->
    gen_server:call(Pid, info).

%% Changes the live bucket without discarding what it has already
%% accounted for. Raising `max_tokens' does NOT hand out the refills
%% that never happened -- what this window spent stays spent and the
%% higher ceiling applies from the next refill. Lowering it clamps what
%% is left, because the operator has just said no more than this many
%% may be spent. A new `refill_interval' is measured from now, so
%% shortening a long interval does not mean waiting out the old one.
-spec set_opts(pid() | atom(), map()) -> ok.
set_opts(Pid, Opts) when is_map(Opts) ->
    gen_server:call(Pid, {set_opts, Opts}).

init(Opts) ->
    MaxTokens = maps:get(max_tokens, Opts, 10),
    RefillInterval = maps:get(refill_interval, Opts, 1000),
    TimerRef = erlang:send_after(RefillInterval, self(), refill),
    {ok, #state{
        max_tokens = MaxTokens,
        tokens = MaxTokens,
        refill_interval = RefillInterval,
        timer_ref = TimerRef
    }}.

handle_call({acquire, Count}, _From, #state{tokens = Tokens} = State) when Tokens >= Count ->
    {reply, ok, State#state{tokens = Tokens - Count}};
handle_call({acquire, _Count}, _From, State) ->
    {reply, {error, rate_limited}, State};
handle_call(available, _From, #state{tokens = Tokens} = State) ->
    {reply, Tokens, State};
handle_call(info, _From, State) ->
    {reply, #{
        max_tokens => State#state.max_tokens,
        tokens => State#state.tokens,
        refill_interval => State#state.refill_interval
    }, State};
handle_call({set_opts, Opts}, _From, State) ->
    {reply, ok, reconfigure(Opts, State)};
handle_call(Request, _From, State) ->
    logger:warning("lachesis_rate_limiter: unexpected call ~p",
                   [Request]),
    {reply, {error, unknown}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(refill, #state{max_tokens = Max, refill_interval = Interval} = State) ->
    TimerRef = erlang:send_after(Interval, self(), refill),
    {noreply, State#state{tokens = Max, timer_ref = TimerRef}};
handle_info(Info, State) ->
    logger:warning("lachesis_rate_limiter: unexpected info ~p",
                   [Info]),
    {noreply, State}.

reconfigure(Opts, #state{max_tokens = Max, tokens = Tokens} = State) ->
    NewMax = maps:get(max_tokens, Opts, Max),
    reschedule(
        maps:get(refill_interval, Opts, unchanged),
        State#state{max_tokens = NewMax, tokens = min(Tokens, NewMax)}).

reschedule(unchanged, State) ->
    State;
reschedule(Interval, #state{timer_ref = TimerRef} = State)
  when is_integer(Interval), Interval > 0 ->
    ok = cancel_refill(TimerRef),
    State#state{
        refill_interval = Interval,
        timer_ref = erlang:send_after(Interval, self(), refill)
    }.

cancel_refill(undefined) ->
    ok;
cancel_refill(TimerRef) ->
    _ = erlang:cancel_timer(TimerRef),
    receive refill -> ok after 0 -> ok end.
