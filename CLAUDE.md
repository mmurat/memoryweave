# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Build & Run

```bash
# Fetch dependencies and compile
rebar3 compile

# Start interactive shell (auto-loads app)
rebar3 shell

# Run eunit tests
rebar3 eunit

# Run a single test module
rebar3 eunit --module mw_wikilink_parser

# Release build (if relx configured later)
rebar3 release
```

Start Erlang with more async I/O threads for vault import:
```bash
ERL_FLAGS="+A 16" rebar3 shell
```

Increase inotify watches for large vaults (Gentoo, root required):
```bash
echo 65536 | sudo tee /proc/sys/fs/inotify/max_user_watches
```

## Architecture Overview

MemoryWeave is a **reactive knowledge graph** where every graph node is a live Erlang `gen_statem` process on the BEAM. Nodes propagate updates to neighbours via direct message-passing — no polling.

### Supervision tree

```
memoryweave_sup (one_for_one)
├── mw_event_log      — ETS ring buffer, 10K events, assigns monotonic seq numbers
├── mw_graph_manager  — node name→PID registry (ETS), cascade depth setting
├── mw_node_sup       — DynamicSupervisor for mw_node processes
└── mw_file_watcher   — inotifywait port for live vault watching
```

### Node state machine (`mw_node`)

Four states with `[state_functions, state_enter]` callback mode:

```
active ──add_fact──► propagating ──(state_timeout 0)──► active
active ──query──────► querying   ──(state_timeout 0)──► active
active ──lock───────► locked     ──(cast unlock)──────► active
```

- Write calls (`add_fact`, `lock`) are **postponed** in `propagating`/`locked`/`querying` states and automatically replayed when returning to `active`.
- Every `state_enter` broadcasts a `node_state_changed` event via `pg` + `mw_event_log`.
- Cascade depth defaults to **2** (configurable via `mw_graph_manager:set_cascade_depth/1`). Loop prevention uses a `Visited` set passed through recursive cascade calls.

### WebSocket layer (`mw_ws_handler`)

- Uses OTP `pg` module (kernel app, OTP 23+). Handlers join `{graph_subscribers, all}` and `{graph_subscribers, {node, NodeId}}` in `websocket_init/1` — **never** in `init/2` (two-process model).
- **Batching:** accumulates events for 50ms or 100 events, then flushes as `{"op":"batch"}`.
- **Backpressure:** drops events and sends `{"op":"falling_behind"}` when mailbox > 1000.
- **Reconnect replay:** client sends `{"op":"resume","last_seq":N}`; server replays from `mw_event_log`. Falls back to full snapshot if gap > 10K events.

### Obsidian vault import

- `mw_vault_importer` processes `.md` files in batches of 50 with `spawn_monitor`.
- `mw_frontmatter_parser` — yamerl YAML between `---` delimiters.
- `mw_wikilink_parser` — regex for all 6 wikilink variants, tags (`#tag`), Dataview inline fields (`key:: value`). All regexes stored in `persistent_term` after first compile.
- `mw_file_watcher` — wraps `inotifywait` in an Erlang port; CREATE/MODIFY/DELETE map to node lifecycle ops.

### Frontend (no build system)

Plain HTML/JS served by Cowboy `cowboy_static`. CDN-loaded Cytoscape.js 3.33.1 with fCoSE layout. Key files in `priv/static/assets/`:

- `ws_client.js` — `MWClient` class: exponential backoff reconnect, sequence tracking, subscription restore.
- `graph_editor.js` — `GraphEditor` class: Cytoscape init, drag guard (prevents backend updates overriding user drag), BFS wave animation, edgehandles, context-menus.
- `app.js` — wires client + editor, toolbar event handlers, `window.mwApp` bridge for context menus.

### Persistence

Mnesia `disc_copies` tables: `mw_nodes` and `mw_edges`. Written via `mnesia:dirty_write` after each `add_fact`. Loaded on startup to restore node processes.

## Key configuration (`config/sys.config`)

| Key | Default | Description |
|---|---|---|
| `http_port` | 8080 | Cowboy listen port |
| `cascade_depth` | 2 | Max neighbour propagation depth |
| `vault_path` | undefined | Auto-watch on startup if set |
| `event_log_size` | 10000 | Ring buffer capacity |
| `batch_interval_ms` | 50 | WebSocket batch flush window |
| `max_batch_size` | 100 | Hard flush limit per batch |
| `max_mailbox` | 1000 | Backpressure threshold |

## Dependencies

| Package | Version | Purpose |
|---|---|---|
| cowboy | 2.14.0 | HTTP + WebSocket server |
| jsx | 3.1.0 | JSON encode/decode |
| yamerl | 0.10.0 | YAML frontmatter parsing |
| inotify-tools | system | Vault file watching (Gentoo: `emerge sys-fs/inotify-tools`) |

## Quick REPL usage

```erlang
% Start a node manually
{ok, Pid} = mw_graph_manager:add_node(<<"alice">>, #{type => person}).

% Add a fact (triggers cascade)
mw_node:add_fact(Pid, <<"role">>, <<"engineer">>).

% Connect two nodes
mw_graph_manager:add_node(<<"project-x">>, #{type => project}).
mw_graph_manager:add_edge(<<"alice">>, <<"project-x">>, works_on).

% Import a vault
mw_vault_importer:import(<<"/home/user/my-vault">>).

% Watch vault for changes
mw_file_watcher:watch(<<"/home/user/my-vault">>).

% Inspect system
:observer.start().
```
