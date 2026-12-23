#include "session.h"
#include "common.h"

#include <atomic>
#include <string>
#include <thread>

namespace mcp {

namespace {
    constexpr ULONGLONG kIdleLimitMinutes = 30;
    std::atomic<ULONGLONG> g_lastActivity{0};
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

void TouchActivity() { g_lastActivity = GetTickCount64(); }

void StartIdleWatchdog() {
    if (CurrentSession() == Session::Attached) return;
    TouchActivity();
    std::thread([] {
        while (GetTickCount64() - g_lastActivity < kIdleLimitMinutes * 60 * 1000)
            Sleep(10 * 1000);
        MCP_LOG("no agent activity; closing the launched game");
        // Terminating skips the engine's shutdown, which would save this game's
        // config over the user's.
        TerminateProcess(GetCurrentProcess(), 0);
    }).detach();
}

} // namespace mcp
