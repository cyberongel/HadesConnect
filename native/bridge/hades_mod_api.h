// HadesModLoader mod ABI (MOD_API_VERSION 2), mirrored from
// TheNormalnij/HadesModLoader core/src/include/HadesModApi.h
#pragma once

#include <cstdint>

#ifndef HADES_MOD_LOADER
#define HADES_MOD_API __declspec(dllexport)
#endif

#define MOD_API_VERSION 2

enum class eGameVariant : uint8_t {
    UNKNOWN,
    VULKAN,
    DX12,
    x86,
};

struct IModApi {
    using GetGameDll_t = void *(__cdecl *)();
    using GetSymbolAddress_t = uint64_t(__cdecl *)(const char *symbolName);
    using LoadDllSymbolds_t = bool(__cdecl *)(void *handle, const char *dllName);

    uint64_t version;
    eGameVariant gameVariant;
    GetGameDll_t GetGameDll;
    GetSymbolAddress_t GetSymbolAddress;
    LoadDllSymbolds_t LoadDllSymbols;
};

#ifdef HADES_MOD_API

extern "C" {
class lua_State;
// Called before the game loads "Main.lua"
HADES_MOD_API void __cdecl HadesModLuaCreated(lua_State *luaState);
// Called when the loader loads this library
HADES_MOD_API bool __cdecl HadesModInit(const IModApi *modApi);
// Called when the loader starts the mod
HADES_MOD_API bool __cdecl HadesModStart();
// Called when the loader stops the mod
HADES_MOD_API bool __cdecl HadesModStop();
}

#endif // HADES_MOD_API
