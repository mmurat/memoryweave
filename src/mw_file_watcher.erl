%% mw_file_watcher — watches an Obsidian vault for live file changes.
%%
%% Uses inotifywait (sys-fs/inotify-tools on Gentoo) via an Erlang port.
%% Events:
%%   CREATE  → spawn new gen_statem node
%%   MODIFY  → re-parse and push updated facts to existing node
%%   DELETE  → stop gen_statem node
%%
%% Start watching: mw_file_watcher:watch(<<"/path/to/vault">>).
%% Stop watching:  mw_file_watcher:stop_watch().

-module(mw_file_watcher).
-behaviour(gen_server).

-export([start_link/0, watch/1, stop_watch/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

%%--------------------------------------------------------------------
%% Public API
%%--------------------------------------------------------------------

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

watch(VaultPath) when is_binary(VaultPath) ->
    gen_server:call(?MODULE, {watch, binary_to_list(VaultPath)});
watch(VaultPath) when is_list(VaultPath) ->
    gen_server:call(?MODULE, {watch, VaultPath}).

stop_watch() ->
    gen_server:call(?MODULE, stop_watch).

%%--------------------------------------------------------------------
%% gen_server callbacks
%%--------------------------------------------------------------------

init([]) ->
    %% Optionally auto-start if vault_path is configured
    VaultPath = application:get_env(memoryweave, vault_path, undefined),
    State = #{port => undefined, vault => undefined},
    case VaultPath of
        undefined -> {ok, State};
        P         -> {ok, start_inotify(P, State)}
    end.

handle_call({watch, VaultPath}, _From, #{port := OldPort} = State) ->
    case OldPort of
        undefined -> ok;
        Port      -> port_close(Port)
    end,
    NewState = start_inotify(VaultPath, State),
    {reply, ok, NewState};

handle_call(stop_watch, _From, #{port := Port} = State) ->
    case Port of
        undefined -> ok;
        P         -> port_close(P)
    end,
    {reply, ok, State#{port => undefined, vault => undefined}};

handle_call(_Req, _From, State) ->
    {reply, ok, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({Port, {data, {eol, Line}}}, #{port := Port} = State) ->
    handle_inotify_line(Line, State),
    {noreply, State};

handle_info({Port, {exit_status, Status}}, #{port := Port} = State) ->
    error_logger:warning_msg("[MW] inotifywait exited with ~p, restarting…~n", [Status]),
    case maps:get(vault, State) of
        undefined -> {noreply, State#{port => undefined}};
        Vault     -> {noreply, start_inotify(Vault, State#{port => undefined})}
    end;

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, #{port := Port}) ->
    case Port of
        undefined -> ok;
        P         -> port_close(P)
    end.

%%--------------------------------------------------------------------
%% Internal
%%--------------------------------------------------------------------

start_inotify(VaultPath, State) ->
    Cmd = lists:flatten(io_lib:format(
        "inotifywait -m -r -e modify,create,delete,moved_to "
        "--format '%w%f %e' ~s",
        [VaultPath]
    )),
    Port = open_port({spawn, Cmd}, [stream, {line, 4096}, exit_status]),
    error_logger:info_msg("[MW] Watching vault: ~s~n", [VaultPath]),
    State#{port => Port, vault => VaultPath}.

handle_inotify_line(Line, _State) ->
    case parse_inotify_line(Line) of
        {FilePath, Event} when Event =:= "CREATE" orelse Event =:= "MOVED_TO" ->
            maybe_handle_md(FilePath, create);
        {FilePath, "MODIFY"} ->
            maybe_handle_md(FilePath, modify);
        {FilePath, "DELETE"} ->
            maybe_handle_md(FilePath, delete);
        _ ->
            ok
    end.

parse_inotify_line(Line) ->
    %% Line format: "/path/to/file.md EVENT"
    case string:split(Line, " ", trailing) of
        [FilePath, Event] -> {FilePath, string:trim(Event)};
        _                 -> skip
    end.

maybe_handle_md(FilePath, Action) ->
    case filename:extension(FilePath) of
        ".md" -> handle_md_event(FilePath, Action);
        _     -> ok
    end.

handle_md_event(FilePath, create) ->
    Id = filepath_to_id(FilePath),
    case mw_graph_manager:lookup_node(Id) of
        error ->
            mw_vault_importer:import_note(FilePath);
        {ok, _} ->
            %% Already exists — treat as modify
            handle_md_event(FilePath, modify)
    end;

handle_md_event(FilePath, modify) ->
    Id = filepath_to_id(FilePath),
    case mw_graph_manager:lookup_node(Id) of
        {ok, Pid} ->
            case file:read_file(FilePath) of
                {ok, Content} ->
                    {ok, FM, Body} = mw_frontmatter_parser:parse(Content),
                    DV   = mw_wikilink_parser:extract_dataview(Body),
                    Tags = mw_vault_importer:extract_combined_tags(FM, Body),
                    Facts = maps:merge(FM, maps:from_list(DV)),
                    maps:foreach(fun(K, V) ->
                        mw_node:add_fact(Pid, K, V)
                    end, Facts#{tags => Tags});
                _ -> ok
            end;
        error ->
            mw_vault_importer:import_note(FilePath)
    end;

handle_md_event(FilePath, delete) ->
    Id = filepath_to_id(FilePath),
    mw_graph_manager:remove_node(Id).

filepath_to_id(FilePath) ->
    Base = filename:basename(FilePath, ".md"),
    list_to_binary(Base).
