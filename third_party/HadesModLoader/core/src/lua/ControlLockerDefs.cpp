//
// Copyright (c) Uladzislau Nikalayevich <thenormalnij@gmail.com>. All rights reserved.
// Licensed under the MIT license. See LICENSE file in the project root for details.
//

#include "pch.h"

#include "ControlLockerDefs.h"
#include "lua.hpp"

#include "../hooks/GamepadCheckHook.h"
#include "../hooks/KeyboardMenuCheckHook.h"
#include "HooksSystem.h"

int EnableGamepadInput(lua_State *L) {
    GamepadCheckHook::Remove();
    return 0;
}

int DisableGamepadInput(lua_State *L) {
    GamepadCheckHook::Install(HooksSystem::Instance()->GetSymbolLoader());
    return 0;
}

int EnableKeyboardMenuInput(lua_State *L) {
    KeyboardMenuCheckHook::Remove();
    return 0;
}

int DisableKeyboardMenuInput(lua_State *L) {
    KeyboardMenuCheckHook::Install(HooksSystem::Instance()->GetSymbolLoader());
    return 0;
}

void ControlLockerDefs::Load(lua_State *L) {
    lua_register(L, "EnableGamepadInput", EnableGamepadInput);
    lua_register(L, "DisableGamepadInput", DisableGamepadInput);

    lua_register(L, "EnableKeyboardMenuInput", EnableKeyboardMenuInput);
    lua_register(L, "DisableKeyboardMenuInput", DisableKeyboardMenuInput);
}
