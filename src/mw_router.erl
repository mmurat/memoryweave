-module(mw_router).
-export([dispatch/0]).

dispatch() ->
    cowboy_router:compile([
        {'_', [
            {"/ws",           mw_ws_handler,  []},
            {"/",             cowboy_static,  {priv_file, memoryweave, "static/index.html"}},
            {"/static/[...]", cowboy_static,  {priv_dir,  memoryweave, "static/assets",
                [{mimetypes, cow_mimetypes, all}]}}
        ]}
    ]).
