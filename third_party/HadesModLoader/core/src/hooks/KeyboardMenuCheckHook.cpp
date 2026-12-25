//
// Copyright (c) Uladzislau Nikalayevich <thenormalnij@gmail.com>. All rights reserved.
// Licensed under the MIT license. See LICENSE file in the project root for details.
//

#include "pch.h"

#include "FunctionHook.h"
#include "KeyboardMenuCheckHook.h"

static FunctionHook<"KeyBoardState::Update", void, void *> keyBoardUpdateHook{};

void KeyboardMenuCheckHook::Install(SymbolLoader &symLoader) {
    if (keyBoardUpdateHook.IsInstalled()) {
        return;
    }

    if (keyBoardUpdateHook.IsReady()) {
        keyBoardUpdateHook.Install();
    } else {
        auto updateKeyboardAddress = symLoader.GetSymbolAddress("KeyBoardState::Update");
        if (!updateKeyboardAddress)
            return;

        keyBoardUpdateHook.Install(reinterpret_cast<void *>(updateKeyboardAddress), 12);
        keyBoardUpdateHook.onPreFunction = [](void *) {
            return false;
        };

    }
}

void KeyboardMenuCheckHook::Remove() {
    keyBoardUpdateHook.Uninstall();
}
