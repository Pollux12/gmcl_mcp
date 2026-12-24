#include "session.h"
#include "common.h"

#include "MinHook.h"

#include <atomic>
#include <cstring>
#include <string>
#include <thread>

namespace mcp {

namespace {
    constexpr ULONGLONG kIdleLimitMinutes = 30;
    std::atomic<ULONGLONG> g_lastActivity{0};
    std::atomic<bool> g_watchdogStopped{false};

    decltype(&CreateMutexA) g_createMutex = nullptr;

    HANDLE WINAPI CreateMutexHook(LPSECURITY_ATTRIBUTES attributes, BOOL owned, LPCSTR name) {
        const bool instanceLock = name && strcmp(name, "hl2_singleton_mutex") == 0;
        return g_createMutex(attributes, owned, instanceLock ? nullptr : name);
    }
}

Session CurrentSession() {
    static const Session session = [] {
        char value[16] = {};
        GetEnvironmentVariableA("GMOD_MCP_SESSION", value, sizeof(value));
        const std::string s(value);
        if (s == "hidden") return Session::Hidden;
        if (s == "visible") return Session::Visible;
        return Session::Attached;
    }();
    return session;
}

const char* SessionName() {
    switch (CurrentSession()) {
    case Session::Hidden: return "hidden";
    case Session::Visible: return "visible";
    default: return "attached";
    }
}

bool InstallInstanceLockBypass() {
    return MH_CreateHookApi(L"kernel32", "CreateMutexA", reinterpret_cast<void*>(&CreateMutexHook),
                            reinterpret_cast<void**>(&g_createMutex)) == MH_OK &&
           MH_EnableHook(MH_ALL_HOOKS) == MH_OK;
}

void TouchActivity() { g_lastActivity = GetTickCount64(); }

void StartIdleWatchdog() {
    if (CurrentSession() == Session::Attached) return;
    TouchActivity();
    std::thread([] {
        while (GetTickCount64() - g_lastActivity < kIdleLimitMinutes * 60 * 1000) {
            Sleep(10 * 1000);
            if (g_watchdogStopped) return;
        }
        MCP_LOG("no agent activity; closing the launched game");
        // Terminating skips the engine's shutdown, which would save this game's
        // config over the user's.
        TerminateProcess(GetCurrentProcess(), 0);
    }).detach();
}

void StopIdleWatchdog() { g_watchdogStopped = true; }

} // namespace mcp
