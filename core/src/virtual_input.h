// virtual_input.h — a mouse and keyboard private to a hidden game.
//
// Input is posted to the game window as the messages Windows sends for a real
// device, so it takes the engine's normal path: key state, binds, VGUI, then the
// player command. Windows has no cursor for a desktop that isn't on screen, so for
// hidden games the cursor and key-state queries are answered from here too.
#pragma once

struct lua_State;

namespace mcp {

// Answers cursor and key-state queries from the virtual devices (hidden games only).
bool InstallVirtualInput();

// Lua: mouse(event, x, y [, button | wheelDelta]); event is one of
// "move", "down", "up", "double", "wheel". Client coordinates.
int NativeMouse(lua_State* L);
// Lua: key(virtualKey, isDown)
int NativeKey(lua_State* L);
// Lua: char(utf16CodeUnit)
int NativeChar(lua_State* L);

} // namespace mcp
