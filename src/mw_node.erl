%% mw_node — core gen_statem process representing a single knowledge graph node.
%%
%% States:
%%   active      — normal operation; accepts all events
%%   propagating — cascading an add_fact to neighbours; writes are postponed
%%   querying    — answering a query; writes are postponed
%%   locked      — edit lock held by a client; writes are postponed
%%
%% Each state_enter broadcasts a node_state_changed event via pg + mw_event_log.

-module(mw_node).
-behaviour(gen_statem).

-export([
    start_link/2,
    add_fact/3,
    get_facts/1,
    query/2,
    lock/1,
    unlock/1,
    add_edge/3,
    remove_edge/3,
    get_state/1,
    stop/1
]).

-export([init/1, callback_mode/0, terminate/3]).
-export([active/3, propagating/3, querying/3, locked/3]).

-define(CASCADE_DEFAULT, 2).

%%--------------------------------------------------------------------
%% Public API
%%--------------------------------------------------------------------

start_link(Id, Data) ->
    gen_statem:start_link(?MODULE, {Id, Data}, []).

add_fact(Pid, Key, Value) ->
    gen_statem:call(Pid, {add_fact, Key, Value}).

get_facts(Pid) ->
    gen_statem:call(Pid, get_facts).

query(Pid, QueryFun) ->
    gen_statem:call(Pid, {query, QueryFun}).

lock(Pid) ->
    gen_statem:call(Pid, lock).

unlock(Pid) ->
    gen_statem:cast(Pid, unlock).

add_edge(Pid, TargetId, RelType) ->
    gen_statem:call(Pid, {add_edge, TargetId, RelType}).

remove_edge(Pid, TargetId, RelType) ->
    gen_statem:call(Pid, {remove_edge, TargetId, RelType}).

get_state(Pid) ->
    gen_statem:call(Pid, get_state).

stop(Pid) ->
    gen_statem:stop(Pid).

%%--------------------------------------------------------------------
%% gen_statem callbacks
%%--------------------------------------------------------------------

callback_mode() -> [state_functions, state_enter].

init({Id, InitData}) ->
    Data = maps:merge(#{
        id        => Id,
        type      => maps:get(type, InitData, note),
        facts     => maps:get(facts, InitData, #{}),
        tags      => maps:get(tags, InitData, []),
        out_edges => maps:get(out_edges, InitData, []),
        in_edges  => maps:get(in_edges, InitData, []),
        created_at => erlang:system_time(millisecond),
        updated_at => erlang:system_time(millisecond)
    }, InitData),
    ok = mw_graph_manager:register_node(Id, self()),
    mw_event_log:push(#{
        type    => node_added,
        node_id => Id,
        data    => node_snapshot(Data),
        timestamp => erlang:system_time(millisecond)
    }),
    {ok, active, Data}.

%%--------------------------------------------------------------------
%% State: active
%%--------------------------------------------------------------------

active(enter, OldState, #{id := Id} = Data) ->
    maybe_broadcast(node_state_changed, OldState, active, Id),
    {keep_state, Data};

active({call, From}, get_facts, Data) ->
    {keep_state, Data, [{reply, From, {ok, maps:get(facts, Data)}}]};

active({call, From}, get_state, Data) ->
    {keep_state, Data, [{reply, From, {ok, active}}]};

active({call, From}, {add_fact, Key, Value}, Data) ->
    NewFacts  = maps:put(Key, Value, maps:get(facts, Data)),
    NewData   = Data#{facts => NewFacts, updated_at => erlang:system_time(millisecond)},
    ok = persist(NewData),
    broadcast_data_updated(NewData),
    ok = cascade_to_neighbours(NewData, 0, sets:new()),
    {next_state, propagating, NewData, [
        {reply, From, ok},
        {state_timeout, 0, done}
    ]};

active({call, From}, {query, QueryFun}, Data) ->
    Result = catch QueryFun(maps:get(facts, Data)),
    {next_state, querying, Data, [
        {reply, From, {ok, Result}},
        {state_timeout, 0, done}
    ]};

active({call, From}, lock, Data) ->
    {next_state, locked, Data, [{reply, From, ok}]};

active({call, From}, {add_edge, TargetId, RelType}, Data) ->
    Edge     = {TargetId, RelType},
    Edges    = maps:get(out_edges, Data),
    NewEdges = case lists:member(Edge, Edges) of
        true  -> Edges;
        false -> [Edge | Edges]
    end,
    NewData = Data#{out_edges => NewEdges},
    mw_event_log:push(#{
        type     => edge_added,
        src_id   => maps:get(id, Data),
        dst_id   => TargetId,
        rel_type => RelType,
        timestamp => erlang:system_time(millisecond)
    }),
    {keep_state, NewData, [{reply, From, ok}]};

active({call, From}, {remove_edge, TargetId, RelType}, Data) ->
    Edge     = {TargetId, RelType},
    Edges    = maps:get(out_edges, Data),
    NewEdges = lists:delete(Edge, Edges),
    NewData  = Data#{out_edges => NewEdges},
    mw_event_log:push(#{
        type     => edge_removed,
        src_id   => maps:get(id, Data),
        dst_id   => TargetId,
        rel_type => RelType,
        timestamp => erlang:system_time(millisecond)
    }),
    {keep_state, NewData, [{reply, From, ok}]};

active(info, {neighbour_updated, _NeighbourId, _Facts, _Depth}, Data) ->
    %% Passive notification from a neighbour cascade — no action needed at default depth
    {keep_state, Data};

active(EventType, Event, Data) ->
    handle_common(EventType, Event, Data, active).

%%--------------------------------------------------------------------
%% State: propagating
%%--------------------------------------------------------------------

propagating(enter, OldState, #{id := Id} = Data) ->
    maybe_broadcast(node_state_changed, OldState, propagating, Id),
    {keep_state, Data};

propagating(state_timeout, done, Data) ->
    {next_state, active, Data};

propagating({call, _From}, {add_fact, _K, _V}, _Data) ->
    {keep_state_and_data, [postpone]};

propagating({call, _From}, lock, _Data) ->
    {keep_state_and_data, [postpone]};

propagating({call, From}, get_facts, Data) ->
    {keep_state, Data, [{reply, From, {ok, maps:get(facts, Data)}}]};

propagating({call, From}, get_state, Data) ->
    {keep_state, Data, [{reply, From, {ok, propagating}}]};

propagating(info, {neighbour_updated, _, _, _}, Data) ->
    {keep_state, Data};

propagating(EventType, Event, Data) ->
    handle_common(EventType, Event, Data, propagating).

%%--------------------------------------------------------------------
%% State: querying
%%--------------------------------------------------------------------

querying(enter, OldState, #{id := Id} = Data) ->
    maybe_broadcast(node_state_changed, OldState, querying, Id),
    {keep_state, Data};

querying(state_timeout, done, Data) ->
    {next_state, active, Data};

querying({call, _From}, {add_fact, _K, _V}, _Data) ->
    {keep_state_and_data, [postpone]};

querying({call, From}, get_facts, Data) ->
    {keep_state, Data, [{reply, From, {ok, maps:get(facts, Data)}}]};

querying({call, From}, get_state, Data) ->
    {keep_state, Data, [{reply, From, {ok, querying}}]};

querying(EventType, Event, Data) ->
    handle_common(EventType, Event, Data, querying).

%%--------------------------------------------------------------------
%% State: locked
%%--------------------------------------------------------------------

locked(enter, OldState, #{id := Id} = Data) ->
    maybe_broadcast(node_state_changed, OldState, locked, Id),
    {keep_state, Data};

locked(cast, unlock, Data) ->
    {next_state, active, Data};

locked({call, _From}, {add_fact, _K, _V}, _Data) ->
    {keep_state_and_data, [postpone]};

locked({call, _From}, lock, _Data) ->
    {keep_state_and_data, [postpone]};

locked({call, From}, get_facts, Data) ->
    {keep_state, Data, [{reply, From, {ok, maps:get(facts, Data)}}]};

locked({call, From}, get_state, Data) ->
    {keep_state, Data, [{reply, From, {ok, locked}}]};

locked(EventType, Event, Data) ->
    handle_common(EventType, Event, Data, locked).

%%--------------------------------------------------------------------
%% Terminate
%%--------------------------------------------------------------------

terminate(_Reason, _State, #{id := Id}) ->
    mw_event_log:push(#{
        type      => node_removed,
        node_id   => Id,
        timestamp => erlang:system_time(millisecond)
    }),
    mw_graph_manager:unregister_node(Id),
    ok.

%%--------------------------------------------------------------------
%% Internal helpers
%%--------------------------------------------------------------------

handle_common({call, From}, get_facts, Data, _State) ->
    {keep_state, Data, [{reply, From, {ok, maps:get(facts, Data)}}]};
handle_common(_EventType, _Event, Data, _State) ->
    {keep_state, Data}.

maybe_broadcast(_Type, Same, Same, _Id) -> ok;
maybe_broadcast(node_state_changed, OldState, NewState, Id) ->
    Event = #{
        type      => node_state_changed,
        node_id   => Id,
        old_state => OldState,
        new_state => NewState,
        timestamp => erlang:system_time(millisecond)
    },
    broadcast(Id, Event).

broadcast_data_updated(#{id := Id, facts := Facts}) ->
    Event = #{
        type      => node_data_updated,
        node_id   => Id,
        facts     => Facts,
        timestamp => erlang:system_time(millisecond)
    },
    broadcast(Id, Event).

broadcast(NodeId, Event) ->
    Seq = mw_event_log:push(Event),
    EventWithSeq = Event#{seq => Seq},
    NodeSubs = pg:get_local_members(memoryweave_ws, {graph_subscribers, {node, NodeId}}),
    AllSubs  = pg:get_local_members(memoryweave_ws, {graph_subscribers, all}),
    Recipients = lists:usort(NodeSubs ++ AllSubs),
    [Pid ! {graph_event, EventWithSeq} || Pid <- Recipients],
    ok.

cascade_to_neighbours(#{id := Id, out_edges := Edges, facts := Facts}, Depth, Visited) ->
    MaxDepth = mw_graph_manager:cascade_depth(),
    case Depth < MaxDepth of
        false -> ok;
        true  ->
            NewVisited = sets:add_element(Id, Visited),
            [begin
                case sets:is_element(TargetId, NewVisited) of
                    true  -> ok;
                    false ->
                        case mw_graph_manager:lookup_node(TargetId) of
                            {ok, Pid} ->
                                Pid ! {neighbour_updated, Id, Facts, Depth + 1};
                            error -> ok
                        end
                end
             end || {TargetId, _RelType} <- Edges],
            ok
    end.

persist(Data) ->
    Record = {mw_nodes,
        maps:get(id, Data),
        maps:get(type, Data),
        maps:get(facts, Data),
        maps:get(tags, Data),
        maps:get(created_at, Data),
        maps:get(updated_at, Data)
    },
    mnesia:dirty_write(Record),
    ok.

node_snapshot(Data) ->
    maps:with([id, type, facts, tags, out_edges, in_edges, created_at], Data).
