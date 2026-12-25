#include "bridge_paths.h"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

#include <chrono>
#include <cstdio>
#include <ctime>
#include <fstream>
#include <sstream>

static std::wstring g_moduleDir;

static std::string narrowUtf8(const std::wstring &wide) {
    if (wide.empty())
        return {};
    int len = WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), nullptr, 0, nullptr, nullptr);
    std::string out(static_cast<size_t>(len), '\0');
    WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), &out[0], len, nullptr, nullptr);
    return out;
}

static std::wstring envPath(const wchar_t *name) {
    wchar_t buf[32768];
    DWORD n = GetEnvironmentVariableW(name, buf, 32768);
    if (n == 0 || n >= 32768)
        return std::wstring();
    return std::wstring(buf, n);
}

void BridgeSetModuleDir(const std::wstring &dir) { g_moduleDir = dir; }
std::wstring BridgeModuleDir() { return g_moduleDir; }
std::string BridgeModuleDirUtf8() { return narrowUtf8(g_moduleDir); }

// HC_CONFIG overrides <moduleDir>/config.txt so two local processes can use different configs.
static std::wstring configPath() {
    std::wstring over = envPath(L"HC_CONFIG");
    if (!over.empty())
        return over;
    if (g_moduleDir.empty())
        return std::wstring();
    return g_moduleDir + L"\\config.txt";
}

bool BridgeReadConfigText(std::string &out) {
    std::wstring path = configPath();
    if (path.empty())
        return false;
    std::ifstream file(path.c_str(), std::ios::binary);
    if (!file.is_open())
        return false;
    std::ostringstream ss;
    ss << file.rdbuf();
    out = ss.str();
    return !file.bad();
}

static void appendLogLine(const std::wstring &path, const std::string &full) {
    // FILE_APPEND_DATA makes each WriteFile an atomic append at EOF; concurrent processes
    // writing the shared legacy log no longer overwrite each other's lines.
    HANDLE h = CreateFileW(path.c_str(), FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_ALWAYS,
                           FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h == INVALID_HANDLE_VALUE)
        return;
    const char *p = full.data();
    DWORD remaining = static_cast<DWORD>(full.size());
    while (remaining > 0) {
        DWORD written = 0;
        if (!WriteFile(h, p, remaining, &written, nullptr) || written == 0)
            break;
        p += written;
        remaining -= written;
    }
    CloseHandle(h);
}

void BridgeLog(const std::string &line) {
    SYSTEMTIME st{};
    GetLocalTime(&st);
    const unsigned long pid = static_cast<unsigned long>(GetCurrentProcessId());
    char prefix[128];
    std::snprintf(prefix, sizeof(prefix), "[%04u-%02u-%02u %02u:%02u:%02u.%03u pid=%lu] ", st.wYear, st.wMonth, st.wDay,
                  st.wHour, st.wMinute, st.wSecond, st.wMilliseconds, pid);

    std::string full = std::string(prefix) + line + "\n";
    OutputDebugStringA(full.c_str());

    // HC_LOG overrides the log destination (single fixed file) when set.
    std::wstring overridePath = envPath(L"HC_LOG");
    if (!overridePath.empty()) {
        appendLogLine(overridePath, full);
        return;
    }
    if (g_moduleDir.empty())
        return;
    // Primary: per-process file hades_connect_<pid>.log (no cross-process contention).
    std::wstring pidPath = g_moduleDir + L"\\hades_connect_" + std::to_wstring(pid) + L".log";
    appendLogLine(pidPath, full);
    // Compatibility: also append to the shared hades_connect.log (atomic FILE_APPEND_DATA).
    appendLogLine(g_moduleDir + L"\\hades_connect.log", full);
}
