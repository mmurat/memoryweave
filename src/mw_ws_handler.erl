%% mw_ws_handler — Cowboy WebSocket handler bridging gen_statem events to browsers.
%%
%% Architecture note: init/2 runs in the HTTP request process; all websocket_*
%% callbacks run in the long-lived connection process. pg:join and monitors MUST
%% be done in websocket_init/1, never in init/2.
%%
%% Features:
%%   - Timer-based batching (50ms window / 100-event hard limit)
%%   - Reconnect replay via mw_event_log (last 10K events)
%%   - Backpressure: drops events when mailbox > 1000, sends falling_behind
%%   - Monitors subscribed node PIDs to detect crashes

-module(mw_ws_handler).
-behaviour(cowboy_websocket).

-export([init/2, websocket_init/1, websocket_handle/2, websocket_info/2, terminate/3]).

-define(BATCH_INTERVAL, 50).
-define(MAX_BATCH_SIZE, 100).
-define(MAX_MAILBOX,   1000).

%%--------------------------------------------------------------------
%% Cowboy callbacks
%%--------------------------------------------------------------------

init(Req, _Opts) ->
    {cowboy_websocket, Req, #{}, #{
        idle_timeout  => 60000,
        max_frame_size => 1048576,
        compress      => true
    }}.

websocket_init(State) ->
    pg:join(memoryweave_ws, {graph_subscribers, all}, self()),
    Welcome = encode(#{op => <<"welcome">>, seq => 0}),
    {[{text, Welcome}], State#{
        seq          => 0,
        batch        => [],
        batch_timer  => undefined,
        subscriptions => [],
        monitors     => #{}
    }, hibernate}.

%%--------------------------------------------------------------------
%% websocket_handle — frames from the browser
%%--------------------------------------------------------------------

websocket_handle({text, Data}, State) ->
    case catch jsx:decode(Data, [return_maps]) of
        {'EXIT', _} ->
            {[{text, encode(#{op => <<"error">>, msg => <<"invalid json">>})}], State};
        Msg ->
            handle_client_msg(Msg, State)
    end;

websocket_handle(_Frame, State) ->
    {ok, State}.

%%--------------------------------------------------------------------
%% websocket_info — messages from the Erlang world
%%--------------------------------------------------------------------

websocket_info({graph_event, Event}, State) ->
    case check_backpressure() of
        ok      -> accumulate_event(Event, State);
        overload ->
            Warn = encode(#{op => <<"falling_behind">>, dropped => 1}),
            {[{text, Warn}], State}
    end;

websocket_info({timeout, TimerRef, flush_batch},
               #{batch_timer := TimerRef} = State) ->
    flush_event_batch(State#{batch_timer => undefined});

websocket_info({'DOWN', Ref, process, _Pid, _Reason}, #{monitors := Mons} = State) ->
    case maps:find(Ref, Mons) of
        {ok, NodeId} ->
            Event = #{op => <<"event">>,
                      event => #{type => <<"node_removed">>, node_id => NodeId,
                                 timestamp => erlang:system_time(millisecond)}},
            NewMons = maps:remove(Ref, Mons),
            {[{text, encode(Event)}], State#{monitors => NewMons}};
        error ->
            {ok, State}
    end;

websocket_info(_Info, State) ->
    {ok, State}.

%%--------------------------------------------------------------------
%% terminate
%%--------------------------------------------------------------------

terminate(_Reason, _Req, #{subscriptions := Subs}) ->
    [pg:leave(memoryweave_ws, Group, self()) || Group <- Subs],
    ok.

%%--------------------------------------------------------------------
%% Client message handlers
%%--------------------------------------------------------------------

handle_client_msg(#{<<"op">> := <<"subscribe">>, <<"target">> := <<"graph">>}, State) ->
    Snapshot = mw_graph_manager:full_snapshot(),
    Msg = encode(#{op => <<"snapshot">>,
                   nodes => maps:get(nodes, Snapshot),
                   edges => maps:get(edges, Snapshot)}),
    {[{text, Msg}], State};

handle_client_msg(#{<<"op">> := <<"subscribe">>,
                    <<"target">> := <<"node">>,
                    <<"node_id">> := NodeId}, #{subscriptions := Subs, monitors := Mons} = State) ->
    Group = {graph_subscribers, {node, NodeId}},
    pg:join(memoryweave_ws, Group, self()),
    NewSubs = [Group | Subs],
    NewMons = case mw_graph_manager:lookup_node(NodeId) of
        {ok, Pid} ->
            Ref = erlang:monitor(process, Pid),
            Mons#{Ref => NodeId};
        error -> Mons
    end,
    {ok, State#{subscriptions => NewSubs, monitors => NewMons}};

handle_client_msg(#{<<"op">> := <<"resume">>, <<"last_seq">> := LastSeq}, State) ->
    replay_since(LastSeq, State);

handle_client_msg(#{<<"op">> := <<"add_node">>, <<"data">> := Data}, State) ->
    Id = maps:get(<<"id">>, Data, generate_id()),
    mw_graph_manager:add_node(Id, atomize_keys(Data)),
    {ok, State};

handle_client_msg(#{<<"op">> := <<"add_edge">>,
                    <<"source">> := Src, <<"target">> := Dst,
                    <<"type">> := RelType}, State) ->
    mw_graph_manager:add_edge(Src, Dst, binary_to_atom(RelType, utf8)),
    {ok, State};

handle_client_msg(#{<<"op">> := <<"remove_node">>, <<"node_id">> := NodeId}, State) ->
    mw_graph_manager:remove_node(NodeId),
    {ok, State};

handle_client_msg(_Unknown, State) ->
    {ok, State}.

%%--------------------------------------------------------------------
%% Batching
%%--------------------------------------------------------------------

accumulate_event(Event, #{batch := Batch, batch_timer := Timer, seq := Seq} = State) ->
    NewSeq   = Seq + 1,
    NewBatch = [{NewSeq, Event} | Batch],
    case length(NewBatch) >= ?MAX_BATCH_SIZE of
        true ->
            cancel_timer_if_defined(Timer),
            flush_event_batch(State#{batch => NewBatch, batch_timer => undefined,
                                     seq => NewSeq});
        false ->
            NewTimer = case Timer of
                undefined ->
                    erlang:start_timer(?BATCH_INTERVAL, self(), flush_batch);
                _ -> Timer
            end,
            {ok, State#{batch => NewBatch, batch_timer => NewTimer, seq => NewSeq},
             hibernate}
    end.

flush_event_batch(#{batch := []} = State) ->
    {ok, State, hibernate};
flush_event_batch(#{batch := Batch} = State) ->
    Events = [#{seq => S, event => E} || {S, E} <- lists:reverse(Batch)],
    Frame = case Events of
        [Single] ->
            encode(#{op => <<"event">>, seq => maps:get(seq, Single),
                     event => maps:get(event, Single)});
        Multiple ->
            encode(#{op => <<"batch">>, events => Multiple})
    end,
    {[{text, Frame}], State#{batch => [], batch_timer => undefined}, hibernate}.

%%--------------------------------------------------------------------
%% Replay
%%--------------------------------------------------------------------

replay_since(LastSeq, State) ->
    MaxSize = application:get_env(memoryweave, event_log_size, 10000),
    Events = mw_event_log:since(LastSeq),
    case length(Events) >= MaxSize of
        true ->
            %% Gap too large — send full snapshot instead
            Snapshot = mw_graph_manager:full_snapshot(),
            Msg = encode(#{op => <<"snapshot">>,
                           nodes => maps:get(nodes, Snapshot),
                           edges => maps:get(edges, Snapshot)}),
            {[{text, Msg}], State};
        false ->
            Frames = [encode(#{op => <<"event">>, seq => S, event => E})
                      || {S, E} <- lists:sort(Events)],
            Msgs = [{text, F} || F <- Frames],
            {Msgs, State}
    end.

%%--------------------------------------------------------------------
%% Helpers
%%--------------------------------------------------------------------

check_backpressure() ->
    {message_queue_len, Len} = process_info(self(), message_queue_len),
    case Len > ?MAX_MAILBOX of
        true  -> overload;
        false -> ok
    end.

encode(Term) ->
    jsx:encode(Term).

generate_id() ->
    list_to_binary(
        lists:flatten(io_lib:format("~.36B", [erlang:unique_integer([positive])]))).

atomize_keys(Map) when is_map(Map) ->
    maps:fold(fun(K, V, Acc) ->
        Acc#{binary_to_atom(K, utf8) => V}
    end, #{}, Map).

cancel_timer_if_defined(undefined) -> ok;
cancel_timer_if_defined(T) -> erlang:cancel_timer(T).
