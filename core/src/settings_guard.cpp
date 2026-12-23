#include "settings_guard.h"
#include "common.h"

#include "MinHook.h"

#include <algorithm>
#include <cstring>
#include <map>
#include <mutex>
#include <string>
#include <vector>

namespace mcp {

namespace {
    const std::wstring kSettingsKey = L"\\software\\valve\\source\\garrysmod\\settings";

    struct Value { DWORD type; std::vector<BYTE> data; };
    std::map<std::string, Value> g_overlay;
    std::mutex g_mutex;

    decltype(&RegSetValueExA)   g_setValue = nullptr;
    decltype(&RegQueryValueExA) g_queryValue = nullptr;

    std::string Lower(const char* s) {
        std::string out(s ? s : "");
        std::transform(out.begin(), out.end(), out.begin(),
                       [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
        return out;
    }

    bool IsSettingsKey(HKEY key) {
        typedef LONG(NTAPI* NtQueryKeyFn)(HANDLE, int, PVOID, ULONG, PULONG);
        static const auto queryKey = reinterpret_cast<NtQueryKeyFn>(
            GetProcAddress(GetModuleHandleA("ntdll.dll"), "NtQueryKey"));
        constexpr int kKeyNameInformation = 3;
        struct { ULONG bytes; wchar_t name[1024]; } info;
        ULONG needed = 0;
        if (!queryKey || queryKey(key, kKeyNameInformation, &info, sizeof(info), &needed) != 0) return false;
        std::wstring path(info.name, info.bytes / sizeof(wchar_t));
        std::transform(path.begin(), path.end(), path.begin(), towlower);
        return path.size() >= kSettingsKey.size() &&
               path.compare(path.size() - kSettingsKey.size(), kSettingsKey.size(), kSettingsKey) == 0;
    }

    LSTATUS WINAPI SetValueHook(HKEY key, LPCSTR name, DWORD reserved, DWORD type, const BYTE* data, DWORD size) {
        if (!IsSettingsKey(key)) return g_setValue(key, name, reserved, type, data, size);
        std::lock_guard<std::mutex> lock(g_mutex);
        g_overlay[Lower(name)] = Value{ type, std::vector<BYTE>(data, data + size) };
        return ERROR_SUCCESS;
    }

    LSTATUS WINAPI QueryValueHook(HKEY key, LPCSTR name, LPDWORD reserved, LPDWORD type, LPBYTE data, LPDWORD size) {
        if (IsSettingsKey(key)) {
            std::lock_guard<std::mutex> lock(g_mutex);
            auto it = g_overlay.find(Lower(name));
            if (it != g_overlay.end()) {
                const Value& value = it->second;
                const DWORD capacity = size ? *size : 0;
                if (type) *type = value.type;
                if (size) *size = static_cast<DWORD>(value.data.size());
                if (!data) return ERROR_SUCCESS;
                if (capacity < value.data.size()) return ERROR_MORE_DATA;
                memcpy(data, value.data.data(), value.data.size());
                return ERROR_SUCCESS;
            }
        }
        return g_queryValue(key, name, reserved, type, data, size);
    }
}

bool InstallSettingsGuard() {
    // The command line has no switch for a bordered window, so seed it here.
    g_overlay["screennoborder"] = Value{ REG_DWORD, std::vector<BYTE>(sizeof(DWORD), 0) };

    const bool ok =
        MH_CreateHookApi(L"advapi32", "RegSetValueExA", reinterpret_cast<void*>(&SetValueHook),
                         reinterpret_cast<void**>(&g_setValue)) == MH_OK &&
        MH_CreateHookApi(L"advapi32", "RegQueryValueExA", reinterpret_cast<void*>(&QueryValueHook),
                         reinterpret_cast<void**>(&g_queryValue)) == MH_OK &&
        MH_EnableHook(MH_ALL_HOOKS) == MH_OK;
    if (ok) MCP_LOG("video settings guard installed");
    else MCP_ERR("video settings guard failed to install");
    return ok;
}

} // namespace mcp
