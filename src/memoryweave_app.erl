-module(memoryweave_app).
-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    ok = ensure_mnesia(),
    {ok, _} = pg:start(memoryweave_ws),
    ok = start_cowboy(),
    memoryweave_sup:start_link().

stop(_State) ->
    ok = cowboy:stop_listener(memoryweave_http),
    ok.

%% ---- internal ----

ensure_mnesia() ->
    mnesia:create_schema([node()]),
    ok = mnesia:start(),
    create_tables(),
    ok.

create_tables() ->
    %% Use disc_copies only when running as a named node; fall back to ram_copies
    %% (nonode@nohost is the default in rebar3 shell without --name).
    StorageType = case node() of
        nonode@nohost -> ram_copies;
        _             -> disc_copies
    end,
    Tables = [
        {mw_nodes, [
            {attributes, [id, type, facts, tags, created_at, updated_at]},
            {StorageType, [node()]}
        ]},
        {mw_edges, [
            {attributes, [src_id, dst_id, rel_type, weight]},
            {type, bag},
            {StorageType, [node()]}
        ]}
    ],
    [case mnesia:create_table(Name, Opts) of
        {atomic, ok}                      -> ok;
        {aborted, {already_exists, Name}} -> ok
     end || {Name, Opts} <- Tables],
    ok.

start_cowboy() ->
    Port = application:get_env(memoryweave, http_port, 8080),
    Dispatch = mw_router:dispatch(),
    {ok, _} = cowboy:start_clear(memoryweave_http,
        [{port, Port}],
        #{env => #{dispatch => Dispatch}}
    ),
    ok.
