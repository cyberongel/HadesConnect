// HadesConnect native bridge (HadesModLoader mod DLL).
// Registers the HC.* Lua bindings (UDP socket, clock, logging, config reading).
#include "hades_mod_api.h"
#include "bridge_paths.h"
#include "lua_bindings.h"

extern "C" {
#include "lua.h"
}

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <string>

static HMODULE g_module = nullptr;

// Long-path safe: growable-by-size buffer (32768 chars covers \\?\-length paths) and
// explicit truncation check (GetModuleFileNameW returns nSize and sets
// ERROR_INSUFFICIENT_BUFFER when the buffer is too small).
static std::wstring queryModuleDir() {
    std::wstring buffer(32768, L'\0');
    DWORD len = GetModuleFileNameW(g_module, &buffer[0], static_cast<DWORD>(buffer.size()));
    if (len == 0 || static_cast<size_t>(len) >= buffer.size())
        return L".";
    buffer.resize(len);
    size_t slash = buffer.find_last_of(L"\\/");
    if (slash == std::wstring::npos)
        return L".";
    return buffer.substr(0, slash);
}

static void ensureModuleDir() {
    if (BridgeModuleDir().empty())
        BridgeSetModuleDir(queryModuleDir());
}

BOOL APIENTRY DllMain(HMODULE hModule, DWORD reason, LPVOID lpvReserved) {
    (void)lpvReserved;
    if (reason == DLL_PROCESS_ATTACH) {
        // Only loader-safe work here: no heap allocation, no Winsock calls.
        g_module = hModule;
        DisableThreadLibraryCalls(hModule);
    }
    // DLL_PROCESS_DETACH: nothing to do. Process exit is reclaimed by the OS; for
    // FreeLibrary the loader calls HadesModStop(), which closes the socket/cleans Winsock.
    return TRUE;
}

extern "C" {

HADES_MOD_API void __cdecl HadesModLuaCreated(lua_State *luaState) {
    ensureModuleDir();
    if (luaState != nullptr) {
        RegisterHadesConnectBindings(luaState);
        BridgeLog("HadesModLuaCreated: HC.* bindings registered tid=" + std::to_string(GetCurrentThreadId()));
    }
}

HADES_MOD_API bool __cdecl HadesModInit(const IModApi *modApi) {
    BridgeSetModuleDir(queryModuleDir());
    if (modApi == nullptr || modApi->version < MOD_API_VERSION)
        return false;
    BridgeLog("HadesModInit: api ok, gameVariant=" + std::to_string(static_cast<int>(modApi->gameVariant)));
    return true;
}

HADES_MOD_API bool __cdecl HadesModStart() {
    ensureModuleDir();
    BridgeLog("HadesModStart");
    return true;
}

HADES_MOD_API bool __cdecl HadesModStop() {
    ensureModuleDir();
    BridgeLog("HadesModStop");
    ShutdownHadesConnectBindings();
    return true;
}

} // extern "C"
