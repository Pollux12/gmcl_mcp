# IPC protocol (MCP server ↔ injected core.dll)

Transport: a Windows **named pipe** at `\\.\pipe\gmod_mcp_<pid>`,
one per game.

Framing: each message is a **4-byte little-endian unsigned length** followed by that
many bytes of **UTF-8 JSON**. Requests and responses use the same framing.

```
+--------------------+-------------------------------+
| uint32 LE length N | N bytes of UTF-8 JSON          |
+--------------------+-------------------------------+
```

### Request

```json
{ "id": 7, "method": "start", "params": { "code": "print('hi')" } }
```

- `id` — client-chosen integer, echoed back for correlation.
- `method` — see table below.
- `params` — object (may be omitted/empty).

### Response (envelope)

```json
{ "id": 7, "ok": true, "result": { "run": 1 } }
```

or on failure:

```json
{ "id": 7, "ok": false, "error": "lua interface not ready" }
```

## Threading

Most methods touch the Lua state and therefore run on the game's **main thread**,
pumped from the agent's `DrawOverlay` hook (see below). The IPC thread enqueues the
request and waits (up to ~8s) for the pump to fulfil it. `ping`, `console_log` are
served directly on the IPC thread (read-only). Each connected client gets its own IPC
thread, so several clients can be connected at once.

## Methods

| method | params | result | thread |
|---|---|---|---|
| `ping` | — | `{launched, hidden, version, lua_ready, realm, bootstrapped}` | ipc |
| `console_log` | `{lines?, sinceId?, filter?, severity?}` | `{lines:[{id,severity,text}], nextId}` | ipc |
| `console_command` | `{command}` | `{ran}` | main |
| `reload_bootstrap` | — | `{reloaded, realm}` | main |
| `start` | `{code}` or `{tool, args}`, `timeoutMs?` | `{run}` | main |
| `poll` | `{run}` | `{finished, output?, returns?[], error?, errors?[], images?[]}` | main |
| `ready` | — | `{ready, realm, map?, player?}` | main |
| `lua_errors` | `{since?, epoch?, limit?, clear?}` | `{epoch, nextSeq, total, errors[]}` | main |
| `events` | `{hook, since?, epoch?}` | `{epoch, seq, events[]}` (registers a watch on `hook`) | main |
| `eval_condition` | `{expr}` | `{truthy, value?, error?}` | main |

`realm` is `client` (in a map), `menu` (main menu, where only the `panels` tool runs) or
`none`.

`console_command` and `reload_bootstrap` are handled in C++. Every other `main`-thread
method is implemented in [`core/lua/bootstrap.lua`](../core/lua/bootstrap.lua) and routed
through `MCP._dispatch(name, argJson)`; unknown methods are forwarded there by name.

### Runs

Tool calls and Lua scripts are both runs: coroutines that can span many frames. `start`
returns at once with a run ID and `poll` reports `finished: false` until the run ends, then
returns everything it produced and forgets it. `tool` is one of `mouse`, `keyboard`,
`player`, `screenshot` or `panels`, and `args` are those of the MCP tool. A script gets the
same tools as functions, plus `wait` and `state`.

Runs are stepped from the agent's `Think` hook. The queue is drained and frames are
captured in `DrawOverlay`, after all HUD and VGUI painting, with `PostRender` standing in
if another addon stops `DrawOverlay`. Only the agent in the live Lua state drains the
queue, because the menu state keeps drawing while the client state is replaced.

### Marks

`marks` (`"panels" | "entities" | "both"`) draws numbered labels on the captured frame and
returns a legend. The `mark` argument of other tools refers to a panel in the most recent
marked screenshot.

### Sequence numbers

`lua_errors` and `events` number entries with a per-Lua-state `seq`; `epoch` identifies the
state. A map load recreates the state and restarts the numbering, so clients pass back the
`epoch` they saw and the agent ignores a stale `since`. `gmod_wait_for` is implemented in
the MCP server by polling these methods plus `console_log` and `ready`.

## Injector

`injector.exe` prints one JSON object: `{"ok":true,...}` or `{"ok":false,"error":"..."}`.

| command | result |
|---|---|
| `list` | `{games:[{pid, injected}]}` |
| `launch hidden\|visible "<game arguments>"` | `{pid}` |
| `inject <pid>` | — |
| `close <pid>` | — (terminates the process) |

`launch` creates the game suspended, loads `core.dll`, waits for its hooks and only then
lets the game run, so settings are protected from the first instruction. A hidden game gets
its own desktop: a starting Source game tells the others on its desktop to release their
video memory, which crashes any that are loading a map.
