# gmod-mcp

[![Build](https://github.com/Pollux12/gmcl_mcp/actions/workflows/build.yml/badge.svg)](https://github.com/Pollux12/gmcl_mcp/actions/workflows/build.yml)

An [MCP](https://modelcontextprotocol.io) server that lets an AI agent **launch, see and
use Garry's Mod to test client-side code**, without disturbing the person at the computer.

`gmod_launch` starts the game on a hidden Windows desktop with a small C++ DLL
(`core.dll`) loaded into it. The DLL:

- **bridges the Lua runtime**: runs scripts that can wait, click, type, move and take
  screenshots in one go, and collects Lua errors;
- **captures screenshots** with GMod's `render.Capture`, including the HUD and menus;
- **delivers real input privately**: clicks, drags, typing and key presses go through the
  game's own window messages, so binds, `input.IsKeyDown` and Derma behave as they do for
  a player while your mouse, keyboard and focus are left alone;
- **runs console commands** and **captures the console**, on the client and on a listen
  server;
- **keeps your settings**: video settings the game tries to save stay in memory.

It is client-side only. Built and verified against the 64-bit Garry's Mod client on
Windows, on the `x86-64` beta branch. See [Branch &amp; bitness](#branch--bitness).

## Architecture

```
AI agent
  │  MCP stdio
  ▼
server/  (TypeScript MCP server)  ──shells out──►  injector.exe  (lists, launches, injects and closes games)
  │  named pipe \\.\pipe\gmod_mcp_<pid> (length-prefixed JSON)
  ▼
core.dll  (injected, x64)
  ├─ session         attached, visible or hidden; closes a launched game after 30 idle
  │                  minutes and keeps it from blocking the user's own copy
  ├─ settings_guard  keeps the game's video settings in memory (launched games)
  ├─ virtual_input   cursor, mouse and keyboard private to the game (launched games)
  ├─ ipc_server      pipe server thread
  ├─ command_queue   hand-off to the main thread
  ├─ pump            window subclass that keeps the agent loaded, and the C function its
  │                  DrawOverlay hook calls to drain the queue
  ├─ lua_bridge      CreateInterface("LUASHARED003") → ILuaInterface, re-resolved each
  │                  frame so it survives map changes
  ├─ engine_console  IVEngineClient::ClientCmd_Unrestricted
  ├─ console_log     tier0 LoggingSystem listener or spew function, whichever exists
  └─ bootstrap.lua   the in-game agent: scripts, tools, panel lookup, error capture
```

See [`docs/protocol.md`](docs/protocol.md) for the wire protocol.

## Install

**Prerequisites:** Windows, **Garry's Mod** (64-bit — the default; see below), **Node.js ≥ 18**.

Every push to `main` is built by [GitHub Actions](.github/workflows/build.yml), and
every tagged version publishes prebuilt binaries — no Visual Studio or premake5 needed
unless you're changing the native code.

1. Grab the latest [release](../../releases/latest) and unzip both archives:
   - `gmod-mcp-native-*-win64.zip` → `core.dll`, `injector.exe`, `bootstrap.lua`
     (keep these three together in one folder — the injector loads `core.dll` from its
     own directory, which in turn loads `bootstrap.lua` from its own directory).
   - `gmod-mcp-server-*.zip` → the built MCP server (`dist/`, `package.json`,
     `package-lock.json`).
2. Install the server's runtime dependencies:

   ```sh
   cd gmod-mcp-server
   npm install --omit=dev
   ```
3. Point the server at the injector — either set `GMOD_MCP_INJECTOR` to the extracted
   `injector.exe` path, or drop the native zip's contents into `build/bin/Release/` next
   to a checkout of this repo (that's where the server auto-discovers it from).

Skip to [Run](#run) once both zips are in place.

### Build from source

Needed if you're changing `core/` or `injector/`.

- **Visual Studio 2022 or 2026**, or their Build Tools (Desktop C++ / MSVC x64) + Windows SDK
- **premake5** (`premake5.exe` on PATH)

Third-party deps are vendored under `core/third_party/` (`garrysmod_common` and
`minhook` as submodules; `json.hpp` and `stb_image_write.h` as single headers).
After cloning:

```sh
git submodule update --init --recursive
```

```powershell
pwsh scripts/build.ps1            # native + server
pwsh scripts/build.ps1 -NoServer  # native only
```

Outputs land in `build/bin/Release/`: `core.dll`, `injector.exe`, and a copy of
`bootstrap.lua` (the bridge loads it from next to the DLL at runtime).

## Run

1. Sign in to Steam. `gmod_launch` starts it when it is not running.
2. Wire the MCP server into your client. Example (`claude_desktop_config.json` /
   Claude Code / Cursor):

   ```json
   {
     "mcpServers": {
       "gmod": {
         "command": "node",
         "args": ["E:/path/to/gmod-mcp/server/dist/index.js"]
       }
     }
   }
   ```

   The server finds `injector.exe` under `build/bin/Release|Debug`; override with the
   `GMOD_MCP_INJECTOR` env var if you moved it. The game is found through Steam; override
   with `GMOD_PATH` (the `GarrysMod` folder).
3. Ask the agent to call `gmod_launch` with a map.

`server/launch-options.txt` holds the game's launch options, such as resolution, tickrate and
FPS cap. It is read at every launch, so changes need no rebuild or restart. When joining a
dedicated server, the server sets the tickrate.

## Tools

| Tool | What it does |
| --- | --- |
| `gmod_launch` | Start a hidden, muted game on a map, a local dedicated server or the main menu. Can also be visible, load workshop addons, or attach to an open game |
| `gmod_close` | Close the launched game |
| `gmod_status` | List open games and who opened them |
| `gmod_lua_run` | Run a Lua script that can `wait()` and call the tools below as functions |
| `gmod_wait_for` | Wait for in-game, a Lua expression, a console line, a hook or a Lua error; survives map changes |
| `gmod_console` | Run a console command and read what it printed, or read the console |
| `gmod_lua_errors` | Structured client Lua errors, merged and incremental |
| `gmod_screenshot` | The screen, a panel or a region, optionally with numbered marks on panels and entities |
| `gmod_panels` | The VGUI tree, or one panel in detail: whether it can be clicked, its state and the Lua that defines it |
| `gmod_mouse` | Hover, click, double-click, drag, scroll, hold |
| `gmod_keyboard` | Type text, press keys and combinations |
| `gmod_player` | Move, look and act as the player |

### One script instead of many calls

```lua
keyboard{key="F4"}
wait(function() return IsValid(MyMenu) end)
mouse{panel=MyMenu.Buy, click=true}
wait(0.5)
screenshot{}
return MyMenu.Total
```

### What a launched game does differently

- It runs with `-insecure`, so it cannot join VAC-secured servers. There is no option to
  turn this off. Test servers need `-insecure` too if they are VAC-secured.
- `connect` accepts only loopback, private network and Tailscale addresses.
- `gmod_close` ends the process, so the game never saves its config. `quit` is refused.
- It closes itself after 30 minutes without a command, unless you have clicked into it.
- Each hidden game has its own desktop, so several can run side by side
  (`allowMultiple`). Each agent session is connected to one game at a time.
- You can open your own game next to it, but not through Steam, which counts any open copy
  as running. Start `bin/win64/gmod.exe` directly.

### Watching

`gmod_launch` with `visible: true` opens a normal window with sound. The agent uses it
exactly as it would a hidden game, with its own cursor drawn in yellow, and your mouse
stays yours. The window can take focus when it opens.

Click into the window to play it yourself with your real mouse and keyboard. The agent's
mouse is refused until you switch to another window; its other tools keep working.

## Development workflow

- **Lua-only changes** (`bootstrap.lua`): copy it next to `core.dll` and change map, or
  send the `reload_bootstrap` method over the pipe.
- **Native changes** (`core.dll`): the DLL is locked while loaded. Close the game, rebuild
  and launch again.
- **Server changes**: `npm run build`, then restart the MCP client.

## Branch & bitness

The injector launches `bin/win64/gmod.exe` (the `x86-64` beta branch) or, where that
doesn't exist, `gmod_win64.exe` in the install root (the main branch). The game runs
Chromium (CEF) helper processes that share its exe name; only the process that isn't a
child of another game counts as a game.

`core.dll` and `injector.exe` are **x64**, so attaching to a 32-bit game is refused.

## Troubleshooting

**Attaching fails with "still loading".** Wait until the game is at the main menu.

**Screenshots and scripts fail at the main menu.** They need a loaded map. `gmod_panels`
and `gmod_console` work there.

**`connect` fails with "Connection failed after 6 retries".** Use the address the server
prints as `Network: IP` when it starts. With a VPN such as Tailscale, that is the VPN
address and `127.0.0.1` does not reach the server.

**A script ends with "the run was lost".** Changing map recreates the client Lua state.
Use `gmod_wait_for` with `inGame` to wait across a map change.

## Safety & scope

Intended for **single-player and your own servers**. `gmod_launch` and `gmod_console`
refuse public addresses, but Lua runs unrestricted. Attaching injects into a game that may
not be running with `-insecure`; joining a server with anti-cheat from it can get you
banned. Held inputs expire on their own, and everything is released when a script ends.

## License

Licensed under the [MIT License](LICENSE).

**No warranty, no responsibility.** This software is provided "as is", without
warranty of any kind, express or implied. I provide **absolutely no warranty** and
accept **no responsibility or liability** whatsoever for anything arising from its use
— including but not limited to game bans, crashes, data loss, or any other damage. You
use it entirely at your own risk.