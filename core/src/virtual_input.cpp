#include "virtual_input.h"
#include "common.h"
#include "pump.h"
#include "session.h"

#include "GarrysMod/Lua/Interface.h"
#include "GarrysMod/Lua/LuaInterface.h"
#include "MinHook.h"

#include <cstring>
#include <string>

namespace mcp {

namespace {
    // Client coordinates. Only the game's main thread writes these.
    POINT g_cursor = { 0, 0 };
    WPARAM g_mouseButtons = 0;
    bool g_keys[256] = {};
    bool g_userControls = false;

    decltype(&GetCursorPos)     g_getCursorPos = nullptr;
    decltype(&SetCursorPos)     g_setCursorPos = nullptr;
    decltype(&GetAsyncKeyState) g_getAsyncKeyState = nullptr;

    BOOL WINAPI GetCursorPosHook(LPPOINT out) {
        HWND window = GameWindow();
        if (!out || !window || g_userControls) return g_getCursorPos(out);
        *out = g_cursor;
        return ClientToScreen(window, out);
    }

    BOOL WINAPI SetCursorPosHook(int x, int y) {
        HWND window = GameWindow();
        if (!window || g_userControls) return g_setCursorPos(x, y);
        POINT p = { x, y };
        ScreenToClient(window, &p);
        g_cursor = p;
        return TRUE;
    }

    SHORT WINAPI GetAsyncKeyStateHook(int key) {
        if (g_userControls) return g_getAsyncKeyState(key);
        return (key >= 0 && key < 256 && g_keys[key]) ? static_cast<SHORT>(0x8000) : 0;
    }

    struct MouseButton { WPARAM mask; UINT down, up, doubled; int key; };
    MouseButton ButtonFor(int button) {
        if (button == 2) return { MK_RBUTTON, WM_RBUTTONDOWN, WM_RBUTTONUP, WM_RBUTTONDBLCLK, VK_RBUTTON };
        if (button == 3) return { MK_MBUTTON, WM_MBUTTONDOWN, WM_MBUTTONUP, WM_MBUTTONDBLCLK, VK_MBUTTON };
        return { MK_LBUTTON, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_LBUTTONDBLCLK, VK_LBUTTON };
    }

    // Translating a key press to text consults the thread's keyboard state, which
    // posted messages don't update.
    void SetKey(int key, bool down) {
        g_keys[key] = down;
        BYTE state[256];
        if (!GetKeyboardState(state)) return;
        state[key] = down ? 0x80 : 0;
        SetKeyboardState(state);
    }

    bool IsExtendedKey(int key) {
        switch (key) {
        case VK_LEFT: case VK_RIGHT: case VK_UP: case VK_DOWN:
        case VK_INSERT: case VK_DELETE: case VK_HOME: case VK_END: case VK_PRIOR: case VK_NEXT:
        case VK_RCONTROL: case VK_RMENU: case VK_DIVIDE: case VK_LWIN: case VK_RWIN: case VK_APPS:
            return true;
        }
        return false;
    }

    // Key messages carry the side-neutral code; the scan code tells the sides apart.
    int NeutralKey(int key) {
        if (key == VK_LSHIFT || key == VK_RSHIFT) return VK_SHIFT;
        if (key == VK_LCONTROL || key == VK_RCONTROL) return VK_CONTROL;
        if (key == VK_LMENU || key == VK_RMENU) return VK_MENU;
        return key;
    }

    // Runs `fn` against the calling Lua thread. The interface keeps a current
    // state that outlives the call, so it is put back afterwards: these functions
    // are called from coroutines.
    template <typename Fn>
    int WithLua(lua_State* L, Fn fn) {
        auto* lua = static_cast<GarrysMod::Lua::ILuaInterface*>(L->luabase);
        lua_State* previous = lua->GetState();
        lua->SetState(L);
        fn(lua);
        lua->SetState(previous);
        return 0;
    }
}

bool InstallVirtualInput() {
    const bool ok =
        MH_CreateHookApi(L"user32", "GetCursorPos", reinterpret_cast<void*>(&GetCursorPosHook),
                         reinterpret_cast<void**>(&g_getCursorPos)) == MH_OK &&
        MH_CreateHookApi(L"user32", "SetCursorPos", reinterpret_cast<void*>(&SetCursorPosHook),
                         reinterpret_cast<void**>(&g_setCursorPos)) == MH_OK &&
        MH_CreateHookApi(L"user32", "GetAsyncKeyState", reinterpret_cast<void*>(&GetAsyncKeyStateHook),
                         reinterpret_cast<void**>(&g_getAsyncKeyState)) == MH_OK &&
        MH_EnableHook(MH_ALL_HOOKS) == MH_OK;
    if (ok) MCP_LOG("virtual input installed");
    else MCP_ERR("virtual input failed to install");
    return ok;
}

void TrackUserControl(UINT msg, WPARAM w) {
    if (msg == WM_ACTIVATE && LOWORD(w) == WA_INACTIVE) {
        g_userControls = false;
        return;
    }
    if (g_userControls || CurrentSession() != Session::Visible) return;
    if (msg != WM_LBUTTONDOWN && msg != WM_RBUTTONDOWN) return;
    // The agent's clicks are posted messages, which have no input source.
    INPUT_MESSAGE_SOURCE source = {};
    if (!GetCurrentInputMessageSource(&source) || source.originId == IMO_UNAVAILABLE) return;
    g_userControls = true;
    StopIdleWatchdog();
    MCP_LOG("the user took over the game");
}

int NativeUserControls(lua_State* L) {
    WithLua(L, [](GarrysMod::Lua::ILuaInterface* lua) { lua->PushBool(g_userControls); });
    return 1;
}

int NativeMouse(lua_State* L) {
    return WithLua(L, [](GarrysMod::Lua::ILuaInterface* lua) {
        HWND window = GameWindow();
        const char* name = lua->GetString(1);
        if (!window || !name) return;
        const std::string event(name);
        g_cursor = { static_cast<LONG>(lua->GetNumber(2)), static_cast<LONG>(lua->GetNumber(3)) };
        const int data = static_cast<int>(lua->GetNumber(4));
        const LPARAM at = MAKELPARAM(g_cursor.x, g_cursor.y);

        if (event == "move") {
            PostMessageW(window, WM_MOUSEMOVE, g_mouseButtons, at);
        } else if (event == "wheel") {
            POINT screen = g_cursor;
            ClientToScreen(window, &screen);
            PostMessageW(window, WM_MOUSEWHEEL,
                         MAKEWPARAM(g_mouseButtons, static_cast<WORD>(static_cast<short>(data * WHEEL_DELTA))),
                         MAKELPARAM(screen.x, screen.y));
        } else {
            const MouseButton button = ButtonFor(data);
            const bool down = event != "up";
            if (down) g_mouseButtons |= button.mask;
            else g_mouseButtons &= ~button.mask;
            SetKey(button.key, down);
            PostMessageW(window, event == "double" ? button.doubled : down ? button.down : button.up,
                         g_mouseButtons, at);
        }
    });
}

int NativeKey(lua_State* L) {
    return WithLua(L, [](GarrysMod::Lua::ILuaInterface* lua) {
        HWND window = GameWindow();
        const int key = static_cast<int>(lua->GetNumber(1));
        const bool down = lua->GetBool(2);
        if (!window || key <= 0 || key > 255) return;

        const bool wasDown = g_keys[key];
        const int neutral = NeutralKey(key);
        SetKey(key, down);
        if (neutral != key) SetKey(neutral, down);

        LPARAM info = 1 | (static_cast<LPARAM>(MapVirtualKeyW(key, MAPVK_VK_TO_VSC)) << 16);
        if (IsExtendedKey(key)) info |= 1 << 24;
        if (wasDown) info |= 1 << 30;
        if (!down) info |= static_cast<LPARAM>(1u << 31);
        const bool system = neutral == VK_MENU || key == VK_F10;
        PostMessageW(window, down ? (system ? WM_SYSKEYDOWN : WM_KEYDOWN) : (system ? WM_SYSKEYUP : WM_KEYUP),
                     neutral, info);
    });
}

int NativeChar(lua_State* L) {
    return WithLua(L, [](GarrysMod::Lua::ILuaInterface* lua) {
        if (HWND window = GameWindow())
            PostMessageW(window, WM_CHAR, static_cast<WPARAM>(lua->GetNumber(1)), 1);
    });
}

} // namespace mcp
