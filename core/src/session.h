// session.h — how this game was started, and the lifetime rules that follow from it.
//
// A game started by `injector launch` carries the GMOD_MCP_SESSION environment
// variable ("hidden" or "visible") and has core.dll loaded before its first
// instruction runs. Injecting into a game somebody else started leaves it unset.
#pragma once

namespace mcp {

enum class Session { Attached, Visible, Hidden };

Session CurrentSession();
// "attached", "visible" or "hidden".
const char* SessionName();

// Keeps a launched game from holding the lock that limits Garry's Mod to one copy,
// so the user can still open their own.
bool InstallInstanceLockBypass();

// Records agent activity. A launched game that sees none for kIdleLimitMinutes
// is terminated by the watchdog, unless it was stopped.
void TouchActivity();
void StartIdleWatchdog();
void StopIdleWatchdog();

} // namespace mcp
