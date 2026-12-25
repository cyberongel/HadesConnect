// overlay.h - native Win32 overlay window for HadesConnect (beta 1.1).
// Owns a topmost layered tool window on its own message-pump thread. The Lua side
// pushes status via OverlaySetStatus() and drains UI commands via OverlayPollCommand().
#pragma once

#include <string>

struct OverlayCommand {
    std::string cmd;  // "host" | "join" | "close"
    std::string host;
    int port = 0;
};

// Starts the overlay thread and creates the window. Returns true once the window exists.
bool OverlayStart(bool visible);
// Stops the overlay thread (posts WM_CLOSE / WM_QUIT and joins).
void OverlayStop();
// Shows or hides the overlay (thread-safe; posts to the window thread).
void OverlayShow(bool show);
bool OverlayIsRunning();
bool OverlayIsVisible();

// Pops one pending UI command (called from the Lua pump thread).
bool OverlayPollCommand(OverlayCommand &out);

// Thread-safe status/config updates (strings are UTF-8).
void OverlaySetStatus(const std::string &state, const std::string &role, int players, double rttMs, bool rttValid,
                      const std::string &remote, const std::string &logLine, int localPort);
void OverlaySetConfig(const std::string &host, int port, const std::string &name);
