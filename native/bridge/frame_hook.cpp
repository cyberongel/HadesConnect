// frame_hook.cpp - HadesConnect native frame hook (disabled in beta 1.0.5).
// All functions are safe no-op stubs: no Lua state is stored, no engine/SDL
// imports are patched, no hooks/threads callbacks are created, and this file
// makes no Lua API or Win32 hook calls.
#include "frame_hook.h"

bool FrameHookInstall() { return false; }

void FrameHookUninstall() {}

bool FrameHookInstalled() { return false; }

void FrameHookSetLuaState(lua_State *L) { (void)L; }

void FrameHookNoteLuaActivity() {}

void FrameHookBeginLoad() {}

void FrameHookMarkWorldReady() {}

long FrameHookTickCount() { return 0; }

std::string FrameHookStats() { return "disabled"; }
