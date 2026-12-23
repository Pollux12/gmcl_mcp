// ipc_server.h — named-pipe server (\\.\pipe\gmod_mcp_<pid>). Runs on its own thread,
// reads length-prefixed JSON requests, dispatches them (directly for read-only
// methods, or via the main-thread command queue), and writes length-prefixed
// JSON responses.
#pragma once

namespace mcp {

// Starts the IPC server thread. Call once.
void StartIpcServer();

} // namespace mcp
