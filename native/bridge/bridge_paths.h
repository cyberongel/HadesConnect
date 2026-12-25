#pragma once
#include <string>

// Directory that holds this bridge DLL (in-game: Content/Mods/HadesConnect; host exe: exe dir).
void BridgeSetModuleDir(const std::wstring &dir);
std::wstring BridgeModuleDir();
std::string BridgeModuleDirUtf8();

// Reads <moduleDir>/config.txt. Returns false if the file does not exist.
bool BridgeReadConfigText(std::string &out);

// Appends one timestamped line to <moduleDir>/hades_connect.log.
void BridgeLog(const std::string &line);
