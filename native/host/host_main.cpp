// Standalone Lua host with the same HC.* native bindings as the in-game bridge DLL.
// Used to run offline tests and to prototype the networking stack outside Hades.
#include "../bridge/bridge_paths.h"
#include "../bridge/lua_bindings.h"

extern "C" {
#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"
}

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <cstdio>
#include <fstream>
#include <sstream>
#include <string>

static std::string toUtf8(const std::wstring &wide) {
    if (wide.empty())
        return {};
    int len = WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), nullptr, 0, nullptr, nullptr);
    std::string out(static_cast<size_t>(len), '\0');
    WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), &out[0], len, nullptr, nullptr);
    return out;
}

// Long-path safe: explicit zero-length and truncation checks.
static std::wstring executableDir() {
    std::wstring buffer(32768, L'\0');
    DWORD len = GetModuleFileNameW(nullptr, &buffer[0], static_cast<DWORD>(buffer.size()));
    if (len == 0 || static_cast<size_t>(len) >= buffer.size())
        return L".";
    buffer.resize(len);
    size_t slash = buffer.find_last_of(L"\\/");
    return slash == std::wstring::npos ? L"." : buffer.substr(0, slash);
}

int wmain(int argc, wchar_t **argv) {
    SetConsoleOutputCP(CP_UTF8);
    BridgeSetModuleDir(executableDir());

    lua_State *L = luaL_newstate();
    if (L == nullptr) {
        std::fprintf(stderr, "lua_host: out of memory\n");
        return 1;
    }
    luaL_openlibs(L);
    RegisterHadesConnectBindings(L);

    // Standard lua-style global 'arg' table, indices starting at 0 for the script itself.
    lua_newtable(L);
    for (int i = 0; i < argc; ++i) {
        std::string a = toUtf8(argv[i]);
        lua_pushlstring(L, a.data(), a.size());
        lua_rawseti(L, -2, i - 1);
    }
    lua_setglobal(L, "arg");

    if (argc < 2) {
        std::fprintf(stderr, "usage: lua_host <script.lua> [args...]\n");
        lua_close(L);
        return 2;
    }

    std::ifstream file(argv[1], std::ios::binary);
    if (!file.is_open()) {
        std::fprintf(stderr, "lua_host: cannot open script\n");
        lua_close(L);
        return 2;
    }
    std::ostringstream ss;
    ss << file.rdbuf();
    std::string source = ss.str();

    std::string chunkName = "@" + toUtf8(argv[1]);
    int status = luaL_loadbufferx(L, source.data(), source.size(), chunkName.c_str(), nullptr);
    if (status == LUA_OK) {
        for (int i = 2; i < argc; ++i) {
            std::string a = toUtf8(argv[i]);
            lua_pushlstring(L, a.data(), a.size());
        }
        status = lua_pcall(L, argc - 2, 0, 0);
    }
    if (status != LUA_OK) {
        const char *msg = lua_tostring(L, -1);
        std::fprintf(stderr, "lua error: %s\n", msg ? msg : "(non-string error)");
        std::fflush(stderr);
        ShutdownHadesConnectBindings();
        lua_close(L);
        return 1;
    }

    ShutdownHadesConnectBindings();
    lua_close(L);
    return 0;
}
