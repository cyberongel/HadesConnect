#pragma once
#include <string>
struct lua_State;

// HadesConnect beta 1.0.5: the native frame hook is disabled.
// Every entry point below is a safe no-op stub kept for symbol/binding
// compatibility. None of them touches Lua, patches engine imports, starts a
// thread, or invokes a callback.
bool FrameHookInstall();                   // always false
void FrameHookUninstall();                 // no-op
bool FrameHookInstalled();                 // always false
void FrameHookSetLuaState(lua_State *L);   // no-op
void FrameHookNoteLuaActivity();           // no-op
void FrameHookBeginLoad();                 // no-op
void FrameHookMarkWorldReady();            // no-op
long FrameHookTickCount();                 // always 0
std::string FrameHookStats();              // always "disabled"
