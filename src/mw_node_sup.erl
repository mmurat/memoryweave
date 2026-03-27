%% mw_node_sup — DynamicSupervisor for mw_node gen_statem processes.

-module(mw_node_sup).
-behaviour(supervisor).

-export([start_link/0, start_node/2, stop_node/1, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

start_node(Id, Data) ->
    supervisor:start_child(?MODULE, [Id, Data]).

stop_node(Pid) ->
    supervisor:terminate_child(?MODULE, Pid).

init([]) ->
    SupFlags = #{
        strategy  => simple_one_for_one,
        intensity => 100,
        period    => 60
    },
    ChildSpec = #{
        id       => mw_node,
        start    => {mw_node, start_link, []},
        restart  => transient,
        shutdown => 5000,
        type     => worker,
        modules  => [mw_node]
    },
    {ok, {SupFlags, [ChildSpec]}}.
