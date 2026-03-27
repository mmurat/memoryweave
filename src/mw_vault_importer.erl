%% mw_vault_importer — imports an Obsidian vault directory into MemoryWeave.
%%
%% Strategy:
%%   1. Discover all .md files (skip .obsidian/)
%%   2. Process in batches of 50 using spawn_monitor for controlled concurrency
%%   3. Each note becomes a gen_statem node with parsed frontmatter + wikilinks
%%   4. Second pass resolves backlinks (bidirectional edges)
%%
%% Run: mw_vault_importer:import(<<"/path/to/vault">>).

-module(mw_vault_importer).
-export([import/1, import_note/1, extract_combined_tags/2]).

-define(BATCH_SIZE, 50).
-define(THREAD_YIELD_MS, 10).

%%--------------------------------------------------------------------
%% Public API
%%--------------------------------------------------------------------

import(VaultPath) when is_binary(VaultPath) ->
    import(binary_to_list(VaultPath));
import(VaultPath) ->
    Pattern = filename:join(VaultPath, "**/*.md"),
    AllFiles = filelib:wildcard(Pattern),
    %% Skip .obsidian/ config directory
    Files = [F || F <- AllFiles,
                  not lists:prefix(filename:join(VaultPath, ".obsidian"), F)],
    error_logger:info_msg("[MW] Importing ~p notes from ~s~n", [length(Files), VaultPath]),
    Batches = partition(?BATCH_SIZE, Files),
    lists:foreach(fun process_batch/1, Batches),
    resolve_backlinks(),
    error_logger:info_msg("[MW] Import complete.~n"),
    ok.

%%--------------------------------------------------------------------
%% Internal
%%--------------------------------------------------------------------

process_batch(Batch) ->
    Pids = [spawn_monitor(?MODULE, import_note, [F]) || F <- Batch],
    [receive {'DOWN', Ref, process, Pid, _} -> ok end || {Pid, Ref} <- Pids],
    timer:sleep(?THREAD_YIELD_MS).

%% Called in a short-lived spawned process.
import_note(FilePath) ->
    case file:read_file(FilePath) of
        {ok, Content} ->
            {ok, FM, Body} = mw_frontmatter_parser:parse(Content),
            Links  = mw_wikilink_parser:extract_wikilinks(Body),
            Tags   = extract_combined_tags(FM, Body),
            DV     = mw_wikilink_parser:extract_dataview(Body),
            Id     = filepath_to_id(FilePath),
            Type   = classify_note(FilePath, FM, Links),

            NodeData = #{
                id        => Id,
                type      => Type,
                facts     => maps:merge(FM, maps:from_list(DV)),
                tags      => Tags,
                out_edges => [{link_id(L), wikilink} || L <- Links, not maps:get(embed, L)],
                filepath  => list_to_binary(FilePath)
            },
            mw_graph_manager:add_node(Id, NodeData);
        {error, Reason} ->
            error_logger:warning_msg("[MW] Cannot read ~s: ~p~n", [FilePath, Reason])
    end.

%% After all nodes are loaded, create tag nodes and resolve wikilinks → edges.
resolve_backlinks() ->
    Nodes = mw_graph_manager:all_nodes(),
    lists:foreach(fun({_Id, Pid}) ->
        case catch mw_node:get_facts(Pid) of
            {ok, Facts} ->
                Tags = maps:get(tags, Facts, []),
                lists:foreach(fun(Tag) ->
                    TagId = <<"#", Tag/binary>>,
                    %% Ensure tag node exists
                    case mw_graph_manager:lookup_node(TagId) of
                        error ->
                            mw_graph_manager:add_node(TagId,
                                #{type => topic, facts => #{label => TagId}});
                        _ -> ok
                    end
                end, Tags);
            _ -> ok
        end
    end, Nodes).

%%--------------------------------------------------------------------
%% Helpers
%%--------------------------------------------------------------------

filepath_to_id(FilePath) ->
    Base = filename:basename(FilePath, ".md"),
    list_to_binary(Base).

link_id(#{page := Page}) ->
    Page.

classify_note(FilePath, FM, Links) ->
    Base = filename:basename(FilePath),
    Dirs = filename:split(filename:dirname(FilePath)),
    case maps:get(<<"type">>, FM, undefined) of
        T when T =/= undefined ->
            try binary_to_existing_atom(T, utf8)
            catch _:_ -> note end;
        undefined ->
            case is_daily_note(Base) of
                true  -> daily_note;
                false ->
                    case lists:any(fun(D) -> string:to_lower(D) =:= "people" end, Dirs) of
                        true  -> person;
                        false ->
                            case length(Links) > 10 of
                                true  -> hub;
                                false -> note
                            end
                    end
            end
    end.

is_daily_note(Filename) ->
    %% Match YYYY-MM-DD pattern
    case re:run(Filename, <<"^\\d{4}-\\d{2}-\\d{2}">>, []) of
        {match, _} -> true;
        nomatch    -> false
    end.

extract_combined_tags(FM, Body) ->
    FMTags   = case maps:get(<<"tags">>, FM, undefined) of
        undefined -> case maps:get(<<"tag">>, FM, undefined) of
            undefined -> [];
            T when is_list(T) -> T;
            T -> [T]
        end;
        T when is_list(T) -> T;
        T -> [T]
    end,
    BodyTags = mw_wikilink_parser:extract_tags(Body),
    lists:usort(FMTags ++ BodyTags).

partition(_, []) -> [];
partition(N, List) ->
    {Head, Tail} = lists:split(min(N, length(List)), List),
    [Head | partition(N, Tail)].
