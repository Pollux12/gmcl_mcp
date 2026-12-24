// virtual_input.h — a mouse and keyboard private to a launched game.
//
// Input is posted to the game window as the messages Windows sends for a real
// device, so it takes the engine's normal path: key state, binds, VGUI, then the
// player command. The cursor and key-state queries are answered from here too: a
// desktop that isn't on screen has no cursor, and in a visible game the real one is
// the user's. A user who clicks into a visible game gets the real devices until they
// leave its window.
#pragma once

#include "common.h"

struct lua_State;

namespace mcp {

// Answers cursor and key-state queries from the virtual devices (launched games only).
bool InstallVirtualInput();

// Hands a visible game to the user when they click into it, and back to the agent
// when they leave. Call for every message the game window receives.
void TrackUserControl(UINT msg, WPARAM w);

// Lua: mouse(event, x, y [, button | wheelDelta]); event is one of
// "move", "down", "up", "double", "wheel". Client coordinates.
int NativeMouse(lua_State* L);
// Lua: key(virtualKey, isDown)
int NativeKey(lua_State* L);
// Lua: char(utf16CodeUnit)
int NativeChar(lua_State* L);
// Lua: userControls() -> bool
int NativeUserControls(lua_State* L);

} // namespace mcp
