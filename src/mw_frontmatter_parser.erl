%% mw_frontmatter_parser — extract YAML frontmatter from Obsidian Markdown files.
%% Uses yamerl to parse the YAML block between leading --- delimiters.
%% Returns: {ok, Frontmatter :: map(), Body :: binary()} | {ok, #{}, Content}

-module(mw_frontmatter_parser).
-export([parse/1]).

%% Regex compiled once and stored in persistent_term.
-define(FM_KEY, {mw_frontmatter_parser, regex}).

parse(Content) when is_binary(Content) ->
    Re = get_regex(),
    case re:run(Content, Re, [{capture, [1, 2], binary}]) of
        {match, [YamlBin, Body]} ->
            FM = parse_yaml(YamlBin),
            {ok, FM, Body};
        nomatch ->
            {ok, #{}, Content}
    end.

%%--------------------------------------------------------------------
%% Internal
%%--------------------------------------------------------------------

get_regex() ->
    case persistent_term:get(?FM_KEY, undefined) of
        undefined ->
            %% Match ^---\n ... \n---\n at the very start of the file
            {ok, Re} = re:compile(
                <<"^---\\r?\\n(.*?)\\r?\\n---\\r?\\n(.*)">>,
                [unicode, dotall]
            ),
            persistent_term:put(?FM_KEY, Re),
            Re;
        Re -> Re
    end.

parse_yaml(<<>>) -> #{};
parse_yaml(YamlBin) ->
    try
        Str = binary_to_list(YamlBin),
        [Doc] = yamerl_constr:string(Str),
        proplist_to_map(Doc)
    catch
        _:_ -> #{}
    end.

proplist_to_map(List) when is_list(List) ->
    case io_lib:char_list(List) of
        true  -> list_to_binary(List);
        false ->
            lists:foldl(fun
                ({K, V}, Acc) ->
                    Key = to_binary(K),
                    Acc#{Key => proplist_to_map(V)};
                (V, Acc) when is_list(Acc) ->
                    Acc ++ [proplist_to_map(V)];
                (V, _Acc) ->
                    proplist_to_map(V)
            end, #{}, List)
    end;
proplist_to_map(V) when is_atom(V)    -> atom_to_binary(V, utf8);
proplist_to_map(V) when is_integer(V) -> V;
proplist_to_map(V) when is_float(V)   -> V;
proplist_to_map(V) when is_binary(V)  -> V;
proplist_to_map(V)                    -> V.

to_binary(K) when is_atom(K)   -> atom_to_binary(K, utf8);
to_binary(K) when is_list(K)   -> list_to_binary(K);
to_binary(K) when is_binary(K) -> K.
