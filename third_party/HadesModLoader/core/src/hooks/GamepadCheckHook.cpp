//
// Copyright (c) Uladzislau Nikalayevich <thenormalnij@gmail.com>. All rights reserved.
// Licensed under the MIT license. See LICENSE file in the project root for details.
//

#include "pch.h"

#include "FunctionHook.h"
#include "GamepadCheckHook.h"

struct Vector2 {
    float x;
    float y;
};

enum DeviceType : uint8_t { Mouse = 0x0, KeyBoard = 0x1, GamePad = 0x2 };

using anykeyhook_t = FunctionHook<"sgg::InputManager::getAnyKeyDownInCurrentState", int, DeviceType, unsigned int>;
static anykeyhook_t getAnyKeyHook{};

using getstyckhook_t = FunctionHook<"sgg::GamePadHandler::GetStickValue", Vector2 *, void *, Vector2 *, unsigned int, unsigned int, int>;
static getstyckhook_t GetStickValueHook{};

void GamepadCheckHook::Install(SymbolLoader &symLoader) {
    if (getAnyKeyHook.IsInstalled()) {
        return;
    }

    if (getAnyKeyHook.IsReady()) {
        getAnyKeyHook.Install();
        GetStickValueHook.Install();
    } else {
        auto getAnyGetAddress = symLoader.GetSymbolAddress("?getAnyKeyDownInCurrentState@@YAHW4DeviceType@@I@Z");
        if (!getAnyGetAddress)
            return;

        auto GetStickValueAddress = symLoader.GetSymbolAddress("?GetStickValue@GamePadHandler@sgg@@AEAA?AVVector2@Vectormath@@W4GamepadButtonId@2@0W4Enum@EControllerIndex@2@@Z");
        if (!GetStickValueAddress)
            return;

        getAnyKeyHook.Install(reinterpret_cast<void *>(getAnyGetAddress), 12);

        static DeviceType usedDeviceType = DeviceType::Mouse;
        getAnyKeyHook.onPreFunction = [](DeviceType deviceType, unsigned int keyMask) {
            usedDeviceType = deviceType;
            return std::pair<bool, int>(true, 0);
        };
        getAnyKeyHook.onPostFunction = [](int ret) {
            if (usedDeviceType == DeviceType::GamePad) {
                return 0;
            }
            return ret;
        };

        GetStickValueHook.Install(reinterpret_cast<void *>(GetStickValueAddress), 12);
        static Vector2* resultPos = nullptr;
        GetStickValueHook.onPreFunction = [](void *, Vector2 * res, unsigned int, unsigned int, int) {
            resultPos = res;
            return std::pair<bool, Vector2*>(true, nullptr);
        };
        GetStickValueHook.onPostFunction = [](Vector2* ret) {
            if (resultPos) {
                resultPos->x = 0.0f;
                resultPos->y = 0.0f;
            }
            return ret;
        };


    }
}

void GamepadCheckHook::Remove() {
    getAnyKeyHook.Uninstall();
    GetStickValueHook.Uninstall();
}
