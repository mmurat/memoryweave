%% mw_event_log — ETS-backed ring buffer storing the last N graph events.
%% Provides monotonically increasing sequence numbers used for WebSocket replay.

-module(mw_event_log).
-behaviour(gen_server).

-export([start_link/0, push/1, since/1, snapshot/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(TAB, mw_event_log_tab).

%%--------------------------------------------------------------------
%% Public API
%%--------------------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Push an event; returns the assigned sequence number.
push(Event) ->
    gen_server:call(?MODULE, {push, Event}).

%% Return all events with seq > LastSeq, in order.
since(LastSeq) ->
    ets:select(?TAB, [{{'$1', '$2'}, [{'>', '$1', LastSeq}], ['$_']}]).

%% Return all stored events (for full snapshot fallback).
snapshot() ->
    ets:tab2list(?TAB).

%%--------------------------------------------------------------------
%% gen_server callbacks
%%--------------------------------------------------------------------

init([]) ->
    ?TAB = ets:new(?TAB, [named_table, ordered_set, public, {read_concurrency, true}]),
    MaxSize = application:get_env(memoryweave, event_log_size, 10000),
    {ok, #{seq => 0, max_size => MaxSize}}.

handle_call({push, Event}, _From, #{seq := Seq, max_size := Max} = State) ->
    NewSeq = Seq + 1,
    ets:insert(?TAB, {NewSeq, Event}),
    evict_old(NewSeq, Max),
    {reply, NewSeq, State#{seq => NewSeq}};

handle_call(_Req, _From, State) ->
    {reply, ok, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

%%--------------------------------------------------------------------
%% Internal
%%--------------------------------------------------------------------

evict_old(NewSeq, Max) when NewSeq > Max ->
    OldSeq = NewSeq - Max,
    ets:delete(?TAB, OldSeq);
evict_old(_, _) ->
    ok.
