//
// Copyright (c) Uladzislau Nikalayevich <thenormalnij@gmail.com>. All rights reserved.
// Licensed under the MIT license. See LICENSE file in the project root for details.
//

#pragma once

#include "SymbolLoader.h"

namespace KeyboardMenuCheckHook {
void Install(class SymbolLoader &symLoader);
void Remove();
}
