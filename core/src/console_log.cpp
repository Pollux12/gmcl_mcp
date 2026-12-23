#include "console_log.h"
#include "common.h"

#include <deque>
#include <mutex>
#include <algorithm>
#include <cctype>

namespace mcp {

namespace {
    constexpr size_t kMaxLines = 4000;
    constexpr int kSeverityError = 3;

    std::mutex g_mutex;
    std::deque<ConsoleLine> g_lines;
    uint64_t g_nextId = 1;
    bool g_installed = false;

    void AddLine(int severity, std::string text) {
        while (!text.empty() && (text.back() == '\n' || text.back() == '\r')) text.pop_back();
        text.erase(0, text.find_first_not_of("\r\n"));
        if (text.empty()) return;
        std::lock_guard<std::mutex> lk(g_mutex);
        g_lines.push_back(ConsoleLine{ g_nextId++, severity, std::move(text) });
        while (g_lines.size() > kMaxLines) g_lines.pop_front();
    }

    // The engine reports Lua errors as ordinary messages: one chunk holding the
    // message and a numbered stack.
    bool IsLuaError(const std::string& chunk) {
        return chunk.find("[ERROR] ") != std::string::npos || chunk.find("\n  1. ") != std::string::npos;
    }

    // Prints arrive in pieces (one per argument or colour), so text is held until
    // its line ends.
    void PushText(int severity, const char* msg) {
        if (!msg) return;
        thread_local std::string pending;
        thread_local int pendingSeverity = 0;

        std::string chunk(msg);
        if (IsLuaError(chunk)) {
            AddLine(pendingSeverity, std::move(pending));
            pending.clear();
            pendingSeverity = 0;
            AddLine(kSeverityError, std::move(chunk));
            return;
        }
        pendingSeverity = std::max(pendingSeverity, severity);
        pending += chunk;
        size_t end;
        while ((end = pending.find('\n')) != std::string::npos) {
            AddLine(pendingSeverity, pending.substr(0, end));
            pending.erase(0, end + 1);
        }
        if (pending.empty()) pendingSeverity = 0;
    }

    // --- tier0 LoggingSystem (old x86-64 beta branch) ---------------------------
    // public/tier0/logging.h ABI (minimal). ILoggingListener has a single virtual
    // method, Log, and NO virtual destructor — so our subclass must match exactly.
    struct Color4 { unsigned char r, g, b, a; };
    struct LoggingContext_t {
        int               m_ChannelID;
        int               m_Flags;
        int               m_Severity; // LS_MESSAGE=0, LS_WARNING=1, LS_ASSERT=2, LS_ERROR=3
        Color4            m_Color;
    };
    struct ILoggingListener {
        virtual void Log(const LoggingContext_t* ctx, const char* message) = 0;
    };
    typedef void (*RegisterListenerFn)(ILoggingListener*);

    struct McpLoggingListener : public ILoggingListener {
        void Log(const LoggingContext_t* ctx, const char* message) override {
            int sev = ctx ? ctx->m_Severity : 0;
            PushText(sev, message);
        }
    };
    McpLoggingListener g_listener;

    bool TryLoggingSystem(HMODULE tier0) {
        auto reg = reinterpret_cast<RegisterListenerFn>(
            GetProcAddress(tier0, "LoggingSystem_RegisterLoggingListener"));
        if (!reg) return false;
        reg(&g_listener);
        MCP_LOG("console capture installed (LoggingSystem listener)");
        return true;
    }

    // --- tier0 spew func (64-bit main branch, and 32-bit builds) ----------------
    enum SpewType_t { SPEW_MESSAGE = 0, SPEW_WARNING, SPEW_ASSERT, SPEW_ERROR, SPEW_LOG };
    enum SpewRetval_t { SPEW_DEBUGGER = 0, SPEW_CONTINUE, SPEW_ABORT };
    typedef SpewRetval_t(*SpewOutputFunc_t)(SpewType_t, const char*);
    typedef void (*SetSpewFn)(SpewOutputFunc_t);
    typedef SpewOutputFunc_t(*GetSpewFn)();

    SpewOutputFunc_t g_originalSpew = nullptr;

    SpewRetval_t SpewHook(SpewType_t type, const char* msg) {
        PushText(type == SPEW_LOG ? SPEW_MESSAGE : static_cast<int>(type), msg);
        if (g_originalSpew) return g_originalSpew(type, msg);
        return SPEW_CONTINUE;
    }

    bool TrySpewFunc(HMODULE tier0) {
        // Source 2013 dbg.h names the setter plain `SpewOutputFunc(SpewOutputFunc_t)`;
        // the 64-bit main-branch tier0 exports exactly that (and no LoggingSystem_*).
        // `SetSpewOutputFunc` is kept as a fallback spelling.
        auto setFn = reinterpret_cast<SetSpewFn>(GetProcAddress(tier0, "SpewOutputFunc"));
        if (!setFn) setFn = reinterpret_cast<SetSpewFn>(GetProcAddress(tier0, "SetSpewOutputFunc"));
        auto getFn = reinterpret_cast<GetSpewFn>(GetProcAddress(tier0, "GetSpewOutputFunc"));
        if (!setFn || !getFn) return false;
        g_originalSpew = getFn();
        setFn(&SpewHook);
        MCP_LOG("console capture installed (tier0 spew func)");
        return true;
    }
}

bool InstallConsoleCapture() {
    if (g_installed) return true;

    HMODULE tier0 = GetModuleHandleA("tier0.dll");
    if (!tier0) return false; // not loaded yet

    // Prefer LoggingSystem (old x86-64 beta branch) when exported; otherwise use the
    // Source 2013 spew function (64-bit main branch since the update, and 32-bit).
    if (TryLoggingSystem(tier0) || TrySpewFunc(tier0)) {
        g_installed = true;
        return true;
    }
    MCP_ERR("no supported tier0 logging entry point found");
    return false;
}

std::vector<ConsoleLine> ReadConsole(uint64_t sinceId, int maxLines,
                                     const std::string& filter, int minSeverity,
                                     uint64_t& nextId) {
    std::string needle = filter;
    std::transform(needle.begin(), needle.end(), needle.begin(),
                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });

    std::vector<ConsoleLine> out;
    std::lock_guard<std::mutex> lk(g_mutex);
    nextId = g_nextId;
    if (maxLines <= 0) maxLines = 200;

    for (const auto& line : g_lines) {
        if (line.id <= sinceId) continue;
        if (line.severity < minSeverity) continue;
        if (!needle.empty()) {
            std::string hay = line.text;
            std::transform(hay.begin(), hay.end(), hay.begin(),
                           [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
            if (hay.find(needle) == std::string::npos) continue;
        }
        out.push_back(line);
    }
    if (static_cast<int>(out.size()) > maxLines)
        out.erase(out.begin(), out.end() - maxLines);
    return out;
}

} // namespace mcp
