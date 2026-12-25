#pragma once
struct lua_State;

// Registers the HC* native functions into the given Lua state.
void RegisterHadesConnectBindings(lua_State *L);

// Closes the global socket and releases Winsock (called on HadesModStop / host shutdown).
void ShutdownHadesConnectBindings();
