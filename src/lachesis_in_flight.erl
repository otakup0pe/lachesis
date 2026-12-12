-module(lachesis_in_flight).
%% @private

%% @doc Per-route in-flight semaphore.
%%
%% Some upstreams admit work by SLOTS -- a fixed number of requests may
%% be concurrently open against them -- rather than by quota over time.
%% A token bucket cannot express that, so capacity is a separate
%% primitive from {@link lachesis_rate_limiter}.
%%
%% A slot belongs to the process that acquired it. The server monitors
%% that process and reclaims the slot when it dies, so a holder that
%% crashes, is killed, or is abandoned cannot leak capacity. {@link
%% release/1} is the prompt path and demonitors with `flush', so the
%% monitor can never decrement a slot that was already released.

-behaviour(gen_server).

-export([start_link/1]).
-export([acquire/1, release/1, info/1, set_max_in_flight/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-type max() :: pos_integer() | unlimited.
-type slot() :: no_slot | {pid(), reference()}.
-type info() :: #{max_in_flight := max(), in_flight := non_neg_integer()}.
-export_type([max/0, slot/0, info/0]).

-record(state, {
    max :: max(),
    holders = #{} :: #{reference() => pid()}
}).

-spec start_link(map()) -> {ok, pid()} | {error, term()}.
start_link(Opts) ->
    gen_server:start_link(?MODULE, Opts, []).

%% The slot names the server it came from, so a slot can only ever be
%% returned to the semaphore that issued it.
-spec acquire(pid()) -> {ok, slot()} | {error, overloaded}.
acquire(Pid) when is_pid(Pid) ->
    case gen_server:call(Pid, acquire) of
        {ok, Ref} -> {ok, {Pid, Ref}};
        {error, overloaded} -> {error, overloaded}
    end.

%% A cast rather than a call: release runs in an `after' block, where
%% raising would replace the error already on its way out, and where a
%% semaphore stopped by a shutting-down application would turn a normal
%% return into an exit. Correctness does not need the round trip -- the
%% monitor is the backstop.
-spec release(slot()) -> ok.
release(no_slot) ->
    ok;
release({Pid, Ref}) when is_pid(Pid), is_reference(Ref) ->
    gen_server:cast(Pid, {release, Ref}).

-spec info(pid()) -> info().
info(Pid) when is_pid(Pid) ->
    gen_server:call(Pid, info).

%% Lowering the cap below the number of slots currently held never
%% evicts a holder. The count drains as those requests finish, and new
%% acquisitions are refused until it is back under the cap.
-spec set_max_in_flight(pid(), max()) -> ok.
set_max_in_flight(Pid, unlimited) when is_pid(Pid) ->
    gen_server:call(Pid, {set_max_in_flight, unlimited});
set_max_in_flight(Pid, Max) when is_pid(Pid), is_integer(Max), Max > 0 ->
    gen_server:call(Pid, {set_max_in_flight, Max}).

init(Opts) ->
    {ok, #state{max = maps:get(max_in_flight, Opts, unlimited)}}.

handle_call(acquire, {Pid, _Tag}, #state{max = unlimited} = State) ->
    {Ref, State1} = admit(Pid, State),
    {reply, {ok, Ref}, State1};
handle_call(acquire, {Pid, _Tag},
            #state{max = Max, holders = Holders} = State)
  when is_integer(Max), map_size(Holders) < Max ->
    {Ref, State1} = admit(Pid, State),
    {reply, {ok, Ref}, State1};
handle_call(acquire, _From, State) ->
    {reply, {error, overloaded}, State};
handle_call(info, _From, #state{max = Max, holders = Holders} = State) ->
    {reply, #{max_in_flight => Max, in_flight => map_size(Holders)}, State};
handle_call({set_max_in_flight, Max}, _From, State) ->
    {reply, ok, State#state{max = Max}};
handle_call(Request, _From, State) ->
    logger:warning("lachesis_in_flight: unexpected call ~p", [Request]),
    {reply, {error, unknown}, State}.

handle_cast({release, Ref}, State) when is_reference(Ref) ->
    {noreply, release_slot(Ref, State)};
handle_cast(Msg, State) ->
    logger:warning("lachesis_in_flight: unexpected cast ~p", [Msg]),
    {noreply, State}.

handle_info({'DOWN', Ref, process, _Pid, _Reason}, State) ->
    {noreply, reclaim_slot(Ref, State)};
handle_info(Info, State) ->
    logger:warning("lachesis_in_flight: unexpected info ~p", [Info]),
    {noreply, State}.

admit(Pid, #state{holders = Holders} = State) ->
    Ref = erlang:monitor(process, Pid),
    {Ref, State#state{holders = Holders#{Ref => Pid}}}.

%% `flush' discards a `DOWN' for this slot that is already queued --
%% a holder that released and then died immediately would otherwise be
%% counted down twice.
release_slot(Ref, #state{holders = Holders} = State) ->
    case maps:take(Ref, Holders) of
        {_Pid, Rest} ->
            true = demonitor(Ref, [flush]),
            State#state{holders = Rest};
        error ->
            State
    end.

reclaim_slot(Ref, #state{holders = Holders} = State) ->
    case maps:take(Ref, Holders) of
        {_Pid, Rest} -> State#state{holders = Rest};
        error -> State
    end.
