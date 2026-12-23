// dllmain.cpp — entry point for the injected core.dll.
//
// On attach we spin up a worker thread (you must not do heavy work or load
// libraries from inside DllMain under the loader lock). The worker installs the
// hooks a launched game needs, starts the IPC server, and subclasses the game
// window (the "pump") once there is one. Everything else — resolving
// Lua, loading the agent, draining commands — happens on the main thread via the
// window subclass and the agent's DrawOverlay hook. No Direct3D device is created.
#include "common.h"
#include "pump.h"
#include "ipc_server.h"
#include "session.h"
#include "settings_guard.h"
#include "virtual_input.h"

#include "MinHook.h"

#include <string>

HMODULE g_hSelfModule = nullptr;

namespace {
    // `injector launch` holds the game's first instruction until this is set.
    void SignalHooksReady() {
        const std::string name = "gmod_mcp_ready_" + std::to_string(GetCurrentProcessId());
        if (HANDLE event = OpenEventA(EVENT_MODIFY_STATE, FALSE, name.c_str())) {
            SetEvent(event);
            CloseHandle(event);
        }
    }

    DWORD WINAPI WorkerMain(LPVOID) {
        MCP_LOG("core.dll worker starting (v" GMOD_MCP_VERSION ")");
        bool guarded = true;
        if (mcp::CurrentSession() != mcp::Session::Attached) {
            guarded = MH_Initialize() == MH_OK && mcp::InstallSettingsGuard() &&
                      mcp::InstallInstanceLockBypass();
            mcp::InstallVirtualInput();
            mcp::StartIdleWatchdog();
        }
        mcp::StartIpcServer();
        if (guarded) SignalHooksReady();

        while (!mcp::InstallPump()) Sleep(100);
        MCP_LOG("core.dll initialised");
        return 0;
    }
}

BOOL APIENTRY DllMain(HMODULE module, DWORD reason, LPVOID /*reserved*/) {
    switch (reason) {
    case DLL_PROCESS_ATTACH:
        g_hSelfModule = module;
        DisableThreadLibraryCalls(module);
        CreateThread(nullptr, 0, &WorkerMain, nullptr, 0, nullptr);
        break;
    case DLL_PROCESS_DETACH:
        // IMPORTANT: it is unsafe to join threads, uninitialise MinHook, or touch
        // other loaded modules here — DllMain runs under the loader lock and that
        // deadlocks/crashes. Hot-eject therefore cannot cleanly unload us; the
        // supported way to reload a rebuilt DLL is to restart the game. We only
        // do work for an explicit, cooperative shutdown (see ipc "shutdown"),
        // never from the loader. So: no-op here.
        break;
    }
    return TRUE;
}
