%% mw_wikilink_parser — extract wikilinks, tags and Dataview inline fields
%% from Obsidian Markdown content using regex only (no AST parser needed).
%%
%% All regexes are compiled once and stored in persistent_term.

-module(mw_wikilink_parser).
-export([extract_wikilinks/1, extract_tags/1, extract_dataview/1]).

-define(PT(Key), {mw_wikilink_parser, Key}).

%%--------------------------------------------------------------------
%% Public API
%%--------------------------------------------------------------------

%% Returns a list of maps:
%%   #{page => binary(), heading => binary()|undefined,
%%     alias => binary()|undefined, embed => boolean()}
extract_wikilinks(Content) when is_binary(Content) ->
    Re      = compiled(wikilink),
    Cleaned = strip_code_blocks(Content),
    case re:run(Cleaned, Re, [global, {capture, all, binary}]) of
        {match, Matches} -> [parse_wikilink(M) || M <- Matches];
        nomatch          -> []
    end.

%% Returns a deduplicated list of tag binaries (without leading #).
extract_tags(Content) when is_binary(Content) ->
    Re = compiled(tag),
    case re:run(Content, Re, [global, {capture, [1], binary}]) of
        {match, Groups} -> lists:usort([G || [G] <- Groups]);
        nomatch         -> []
    end.

%% Returns a list of {Key :: binary(), Value :: binary()} pairs from
%% Dataview inline fields (both full-line and bracketed variants).
extract_dataview(Content) when is_binary(Content) ->
    FullLine  = extract_with(compiled(dv_full), Content),
    Bracketed = extract_with(compiled(dv_bracket), Content),
    lists:usort(FullLine ++ Bracketed).

%%--------------------------------------------------------------------
%% Internal — regex compilation
%%--------------------------------------------------------------------

compiled(Name) ->
    case persistent_term:get(?PT(Name), undefined) of
        undefined ->
            Re = compile(Name),
            persistent_term:put(?PT(Name), Re),
            Re;
        Re -> Re
    end.

compile(wikilink) ->
    %% Groups: 1=embed(!), 2=page, 3=heading, 4=alias
    {ok, Re} = re:compile(
        <<"(!)?\\[\\[([^|\\]#\\[]+)(?:#([^|\\]]+))?(?:\\|([^\\]]+))?\\]\\]">>,
        [unicode]),
    Re;
compile(tag) ->
    %% Tags: #tag at word boundary, supports nested tags (tag/sub)
    {ok, Re} = re:compile(
        <<"(?:^|\\s)#([a-zA-Z][a-zA-Z0-9_/-]*)">>,
        [unicode, multiline]),
    Re;
compile(dv_full) ->
    %% Full-line Dataview: "key:: value"
    {ok, Re} = re:compile(
        <<"^([\\w][\\w\\s]*?)::[ \\t]+(.+)$">>,
        [unicode, multiline]),
    Re;
compile(dv_bracket) ->
    %% Bracketed Dataview: "[key:: value]" or "(key:: value)"
    {ok, Re} = re:compile(
        <<"[\\[\\(]([\\w][\\w\\s]*?)::[ \\t]+(.+?)[\\]\\)]">>,
        [unicode]),
    Re.

%%--------------------------------------------------------------------
%% Internal — helpers
%%--------------------------------------------------------------------

parse_wikilink([_Full, Embed, Page | Rest]) ->
    Heading = case Rest of [H | _] when H =/= <<>> -> H; _ -> undefined end,
    Alias   = case Rest of [_, A | _] when A =/= <<>> -> A; _ -> undefined end,
    #{
        page    => trim(Page),
        heading => Heading,
        alias   => Alias,
        embed   => Embed =:= <<"!">>
    }.

extract_with(Re, Content) ->
    case re:run(Content, Re, [global, {capture, [1, 2], binary}]) of
        {match, Groups} -> [{K, trim(V)} || [K, V] <- Groups];
        nomatch         -> []
    end.

%% Remove fenced code blocks (```...```) and inline code (`...`) to avoid
%% false-positive wikilink / tag matches inside code.
strip_code_blocks(Content) ->
    Re = compiled_strip(),
    re:replace(Content, Re, <<" ">>, [global, {return, binary}]).

compiled_strip() ->
    case persistent_term:get(?PT(strip), undefined) of
        undefined ->
            {ok, Re} = re:compile(<<"```[\\s\\S]*?```|`[^`]+`">>, [unicode]),
            persistent_term:put(?PT(strip), Re),
            Re;
        Re -> Re
    end.

trim(B) when is_binary(B) ->
    re:replace(B, <<"^\\s+|\\s+$">>, <<>>, [global, {return, binary}]);
trim(undefined) -> undefined.
