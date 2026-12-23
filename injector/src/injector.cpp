// injector.cpp — native launcher for gmod-mcp (x64).
//
// Subcommands (one JSON object on stdout):
//   injector list                            running games
//   injector launch <hidden|visible> [args]  start a game with core.dll loaded first
//   injector inject <pid>                    load core.dll into a running game
//   injector close <pid>                     terminate a game
//
// Must be the same bitness as the target: x64, matching the 64-bit game.
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <tlhelp32.h>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <regex>
#include <sstream>
#include <string>
#include <vector>

namespace {

const char* kDll = "core.dll";

std::string JsonEscape(const std::string& s) {
    std::string o;
    for (char c : s) {
        switch (c) {
        case '"': o += "\\\""; break;
        case '\\': o += "\\\\"; break;
        case '\n': o += "\\n"; break;
        case '\r': break;
        case '\t': o += "\\t"; break;
        default: o += c;
        }
    }
    return o;
}

int Succeed(const std::string& fields) {
    printf("{\"ok\":true%s%s}\n", fields.empty() ? "" : ",", fields.c_str());
    return 0;
}

int Fail(const std::string& error) {
    printf("{\"ok\":false,\"error\":\"%s\"}\n", JsonEscape(error).c_str());
    return 1;
}

std::wstring Widen(const std::string& s) {
    const int n = MultiByteToWideChar(CP_ACP, 0, s.c_str(), -1, nullptr, 0);
    std::wstring out(n, L'\0');
    MultiByteToWideChar(CP_ACP, 0, s.c_str(), -1, &out[0], n);
    out.resize(n - 1);
    return out;
}

bool Exists(const std::string& path) {
    return GetFileAttributesA(path.c_str()) != INVALID_FILE_ATTRIBUTES;
}

std::string ExeDir() {
    char path[MAX_PATH];
    GetModuleFileNameA(nullptr, path, MAX_PATH);
    std::string p(path);
    return p.substr(0, p.find_last_of("\\/"));
}

bool HasModule(DWORD pid, const char* name) {
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE | TH32CS_SNAPMODULE32, pid);
    if (snap == INVALID_HANDLE_VALUE) return false;
    MODULEENTRY32 me = {};
    me.dwSize = sizeof(me);
    bool found = false;
    for (BOOL ok = Module32First(snap, &me); ok && !found; ok = Module32Next(snap, &me))
        found = _stricmp(me.szModule, name) == 0;
    CloseHandle(snap);
    return found;
}

std::vector<PROCESSENTRY32> Processes() {
    std::vector<PROCESSENTRY32> out;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == INVALID_HANDLE_VALUE) return out;
    PROCESSENTRY32 pe = {};
    pe.dwSize = sizeof(pe);
    for (BOOL ok = Process32First(snap, &pe); ok; ok = Process32Next(snap, &pe)) out.push_back(pe);
    CloseHandle(snap);
    return out;
}

bool IsGameName(const char* exe) {
    return _stricmp(exe, "gmod.exe") == 0 || _stricmp(exe, "gmod_win64.exe") == 0;
}

// The game's Chromium helpers share its exe name, so only processes started by
// something other than the game itself count.
std::vector<PROCESSENTRY32> Games() {
    const auto all = Processes();
    std::vector<PROCESSENTRY32> games;
    for (const auto& p : all) {
        if (!IsGameName(p.szExeFile)) continue;
        bool helper = false;
        for (const auto& parent : all)
            helper |= parent.th32ProcessID == p.th32ParentProcessID && IsGameName(parent.szExeFile);
        if (!helper) games.push_back(p);
    }
    return games;
}

bool IsGame(DWORD pid) {
    for (const auto& game : Games())
        if (game.th32ProcessID == pid) return true;
    return false;
}

bool Is64Bit(DWORD pid) {
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!h) return true;
    BOOL wow64 = FALSE;
    const BOOL ok = IsWow64Process(h, &wow64);
    CloseHandle(h);
    return !(ok && wow64);
}

std::string SteamDir() {
    char path[MAX_PATH] = {};
    DWORD size = sizeof(path);
    RegGetValueA(HKEY_CURRENT_USER, "Software\\Valve\\Steam", "SteamPath", RRF_RT_REG_SZ, nullptr, path, &size);
    return path;
}

// GMOD_PATH, or the Steam library that has Garry's Mod (app 4000) installed.
std::string FindGameDir() {
    if (const char* env = getenv("GMOD_PATH")) return env;
    std::ifstream file(SteamDir() + "\\steamapps\\libraryfolders.vdf");
    std::stringstream text;
    text << file.rdbuf();
    const std::string vdf = text.str();
    const std::regex pathEntry("\"path\"\\s+\"([^\"]+)\"");
    for (std::sregex_iterator it(vdf.begin(), vdf.end(), pathEntry), end; it != end; ++it) {
        const std::string library = std::regex_replace((*it)[1].str(), std::regex("\\\\\\\\"), "\\");
        if (Exists(library + "\\steamapps\\appmanifest_4000.acf")) return library + "\\steamapps\\common\\GarrysMod";
    }
    return "";
}

bool LoadDll(HANDLE process, std::string& err) {
    const std::wstring path = Widen(ExeDir() + "\\" + kDll);
    const SIZE_T bytes = (path.size() + 1) * sizeof(wchar_t);
    void* remote = VirtualAllocEx(process, nullptr, bytes, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    if (!remote) { err = "VirtualAllocEx failed"; return false; }

    DWORD module = 0; // low 32 bits of the HMODULE on success
    if (WriteProcessMemory(process, remote, path.c_str(), bytes, nullptr)) {
        auto loadLibrary = reinterpret_cast<LPTHREAD_START_ROUTINE>(
            GetProcAddress(GetModuleHandleW(L"kernel32.dll"), "LoadLibraryW"));
        if (HANDLE thread = CreateRemoteThread(process, nullptr, 0, loadLibrary, remote, 0, nullptr)) {
            WaitForSingleObject(thread, 10000);
            GetExitCodeThread(thread, &module);
            CloseHandle(thread);
        }
    }
    VirtualFreeEx(process, remote, 0, MEM_RELEASE);
    if (!module) err = "could not load core.dll into the game";
    return module != 0;
}

int List() {
    std::string games;
    for (const auto& game : Games()) {
        if (!games.empty()) games += ",";
        const DWORD pid = game.th32ProcessID;
        games += "{\"pid\":" + std::to_string(pid) +
                 ",\"injected\":" + (HasModule(pid, kDll) ? "true" : "false") + "}";
    }
    return Succeed("\"games\":[" + games + "]");
}

int Launch(bool hidden, const std::string& args) {
    bool steam = false;
    for (const auto& p : Processes()) steam |= _stricmp(p.szExeFile, "steam.exe") == 0;
    if (!steam) return Fail("Steam is not running");

    const std::string dir = FindGameDir();
    if (dir.empty()) return Fail("Garry's Mod install not found; set GMOD_PATH to its folder");
    std::string exe = dir + "\\bin\\win64\\gmod.exe";
    if (!Exists(exe)) exe = dir + "\\gmod_win64.exe";
    if (!Exists(exe)) return Fail("no 64-bit Garry's Mod executable in " + dir);

    STARTUPINFOW si = {};
    si.cb = sizeof(si);
    // One desktop per game: a starting Source game tells the others on its desktop to
    // release their video memory, which crashes any that are loading a map.
    std::wstring desktop = L"gmod-mcp-" + std::to_wstring(GetCurrentProcessId());
    if (hidden) {
        // Held until this process exits, by which time the game has joined it.
        if (!CreateDesktopW(desktop.c_str(), nullptr, nullptr, 0, GENERIC_ALL, nullptr))
            return Fail("could not create the hidden desktop");
        si.lpDesktop = &desktop[0];
    }

    SetEnvironmentVariableA("GMOD_MCP_SESSION", hidden ? "hidden" : "visible");
    std::wstring command = Widen("\"" + exe + "\" " + args);
    PROCESS_INFORMATION pi = {};
    if (!CreateProcessW(nullptr, &command[0], nullptr, nullptr, FALSE, CREATE_SUSPENDED, nullptr,
                        Widen(dir).c_str(), &si, &pi))
        return Fail("could not start " + exe);

    const std::string eventName = "gmod_mcp_ready_" + std::to_string(pi.dwProcessId);
    HANDLE hooksReady = CreateEventA(nullptr, TRUE, FALSE, eventName.c_str());
    std::string err;
    if (LoadDll(pi.hProcess, err) && WaitForSingleObject(hooksReady, 10000) != WAIT_OBJECT_0)
        err = "core.dll did not install its hooks; the game was not started";
    if (!err.empty()) {
        TerminateProcess(pi.hProcess, 1);
        return Fail(err);
    }
    ResumeThread(pi.hThread);
    return Succeed("\"pid\":" + std::to_string(pi.dwProcessId));
}

int Inject(DWORD pid) {
    if (!IsGame(pid)) return Fail("process " + std::to_string(pid) + " is not a running Garry's Mod");
    if (HasModule(pid, kDll)) return Succeed("");
    if (!Is64Bit(pid)) return Fail("this Garry's Mod is 32-bit; core.dll needs the 64-bit game");
    if (!HasModule(pid, "lua_shared.dll")) return Fail("Garry's Mod is still loading; wait for the main menu");
    HANDLE process = OpenProcess(PROCESS_CREATE_THREAD | PROCESS_QUERY_INFORMATION | PROCESS_VM_OPERATION |
                                 PROCESS_VM_WRITE | PROCESS_VM_READ, FALSE, pid);
    if (!process) return Fail("could not open the game process (is it running as administrator?)");
    std::string err;
    const bool ok = LoadDll(process, err);
    CloseHandle(process);
    return ok ? Succeed("") : Fail(err);
}

int Close(DWORD pid) {
    if (!IsGame(pid)) return Fail("process " + std::to_string(pid) + " is not a running Garry's Mod");
    HANDLE process = OpenProcess(PROCESS_TERMINATE | SYNCHRONIZE, FALSE, pid);
    if (!process) return Fail("could not open the game process");
    const BOOL ok = TerminateProcess(process, 0);
    WaitForSingleObject(process, 5000);
    CloseHandle(process);
    return ok ? Succeed("") : Fail("could not terminate the game");
}

} // namespace

int main(int argc, char** argv) {
    const std::string cmd = argc > 1 ? argv[1] : "";
    const std::string arg = argc > 2 ? argv[2] : "";
    if (cmd == "list") return List();
    if (cmd == "launch" && (arg == "hidden" || arg == "visible"))
        return Launch(arg == "hidden", argc > 3 ? argv[3] : "");
    if (cmd == "inject" && !arg.empty()) return Inject(strtoul(arg.c_str(), nullptr, 10));
    if (cmd == "close" && !arg.empty()) return Close(strtoul(arg.c_str(), nullptr, 10));
    return Fail("usage: injector <list | launch hidden|visible [args] | inject pid | close pid>");
}
