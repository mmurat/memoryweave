-module(memoryweave_sup).
-behaviour(supervisor).

-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    SupFlags = #{
        strategy  => one_for_one,
        intensity => 10,
        period    => 60
    },
    Children = [
        child(mw_event_log,    mw_event_log,    worker),
        child(mw_graph_manager, mw_graph_manager, worker),
        #{
            id       => mw_node_sup,
            start    => {mw_node_sup, start_link, []},
            restart  => permanent,
            shutdown => infinity,
            type     => supervisor,
            modules  => [mw_node_sup]
        },
        child(mw_file_watcher, mw_file_watcher, worker)
    ],
    {ok, {SupFlags, Children}}.

child(Id, Module, Type) ->
    #{
        id       => Id,
        start    => {Module, start_link, []},
        restart  => permanent,
        shutdown => 5000,
        type     => Type,
        modules  => [Module]
    }.
