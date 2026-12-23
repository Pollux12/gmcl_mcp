// settings_guard.h — keeps a launched game's video settings out of the registry.
//
// Garry's Mod stores resolution and window mode in one per-user registry key, and
// saves whatever -w/-h it was started with. The guard gives this process a private
// copy-on-write view of that key: writes stay in memory, and reads see them.
#pragma once

namespace mcp {

// Must run before the engine first reads its video settings.
bool InstallSettingsGuard();

} // namespace mcp
