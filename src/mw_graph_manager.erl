%% mw_graph_manager — Registry for all live mw_node processes.
%% Maintains a name→PID ETS table and the global cascade depth setting.
%% Also generates the full graph snapshot consumed by new WebSocket clients.

-module(mw_graph_manager).
-behaviour(gen_server).

-export([
    start_link/0,
    register_node/2,
    unregister_node/1,
    lookup_node/1,
    all_nodes/0,
    add_node/2,
    remove_node/1,
    add_edge/3,
    remove_edge/3,
    cascade_depth/0,
    set_cascade_depth/1,
    full_snapshot/0
]).

-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(TAB, mw_nodes_tab).

%%--------------------------------------------------------------------
%% Public API
%%--------------------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

register_node(Id, Pid) ->
    gen_server:call(?MODULE, {register, Id, Pid}).

unregister_node(Id) ->
    gen_server:cast(?MODULE, {unregister, Id}).

lookup_node(Id) ->
    case ets:lookup(?TAB, Id) of
        [{Id, Pid}] -> {ok, Pid};
        []          -> error
    end.

all_nodes() ->
    ets:tab2list(?TAB).

add_node(Id, Data) ->
    {ok, Pid} = mw_node_sup:start_node(Id, Data),
    {ok, Pid}.

remove_node(Id) ->
    case lookup_node(Id) of
        {ok, Pid} -> mw_node_sup:stop_node(Pid);
        error     -> ok
    end.

add_edge(SrcId, DstId, RelType) ->
    case lookup_node(SrcId) of
        {ok, Pid} -> mw_node:add_edge(Pid, DstId, RelType);
        error     -> {error, not_found}
    end.

remove_edge(SrcId, DstId, RelType) ->
    case lookup_node(SrcId) of
        {ok, Pid} -> mw_node:remove_edge(Pid, DstId, RelType);
        error     -> {error, not_found}
    end.

cascade_depth() ->
    case persistent_term:get({memoryweave, cascade_depth}, undefined) of
        undefined ->
            D = application:get_env(memoryweave, cascade_depth, 2),
            persistent_term:put({memoryweave, cascade_depth}, D),
            D;
        D -> D
    end.

set_cascade_depth(D) when is_integer(D), D >= 0 ->
    persistent_term:put({memoryweave, cascade_depth}, D),
    ok.

%% Returns a map suitable for JSON serialisation and Cytoscape initialisation.
full_snapshot() ->
    Nodes = [begin
        case catch mw_node:get_facts(Pid) of
            {ok, Facts} ->
                #{id => Id, data => Facts};
            _ ->
                #{id => Id, data => #{}}
        end
     end || {Id, Pid} <- all_nodes()],
    %% Edges come from Mnesia for consistency
    EdgeRecords = mnesia:dirty_match_object({mw_edges, '_', '_', '_', '_'}),
    Edges = [#{source => Src, target => Dst, rel_type => RelType, weight => W}
             || {mw_edges, Src, Dst, RelType, W} <- EdgeRecords],
    #{nodes => Nodes, edges => Edges}.

%%--------------------------------------------------------------------
%% gen_server callbacks
%%--------------------------------------------------------------------

init([]) ->
    ?TAB = ets:new(?TAB, [named_table, set, public, {read_concurrency, true}]),
    {ok, #{}}.

handle_call({register, Id, Pid}, _From, State) ->
    ets:insert(?TAB, {Id, Pid}),
    erlang:monitor(process, Pid),
    {reply, ok, State};

handle_call(_Req, _From, State) ->
    {reply, ok, State}.

handle_cast({unregister, Id}, State) ->
    ets:delete(?TAB, Id),
    {noreply, State};

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({'DOWN', _Ref, process, Pid, _Reason}, State) ->
    %% Node process died — clean up registry
    case ets:match(?TAB, {'$1', Pid}) of
        [[Id]] -> ets:delete(?TAB, Id);
        []     -> ok
    end,
    {noreply, State};

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.
