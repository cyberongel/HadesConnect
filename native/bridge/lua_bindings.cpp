#include "lua_bindings.h"

extern "C" {
#include "lua.h"
#include "lauxlib.h"
int hc_useEngineDummy(void);
}

#include "bridge_paths.h"
#include "net_udp.h"
#include "overlay.h"
#include "frame_hook.h"

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <string>
#include <vector>

static UdpSocket g_socket;
static std::string g_defaultPeerIp;
static uint16_t g_defaultPeerPort = 0;

static void ensureDefaultPeer(const std::string &ip, uint16_t port) {
    g_defaultPeerIp = ip;
    g_defaultPeerPort = port;
}

// bool HCNetHost(port)  port==0 -> ephemeral
static int LuaHCNetHost(lua_State *L) {
    lua_Number pn = luaL_optnumber(L, 1, 27777);
    if (!(pn >= 0 && pn <= 65535))
        return luaL_error(L, "HCNetHost: port out of range (0-65535; 0 picks an ephemeral port)");
    g_defaultPeerIp.clear(); // a fresh host session must not inherit an old NetJoin peer
    g_defaultPeerPort = 0;
    bool ok = g_socket.open(static_cast<uint16_t>(pn));
    lua_pushboolean(L, ok);
    return 1;
}

// bool HCNetJoin(ip, port)
static int LuaHCNetJoin(lua_State *L) {
    const char *ip = luaL_checkstring(L, 1);
    lua_Number pn = luaL_optnumber(L, 2, 27777);
    if (!(pn >= 1 && pn <= 65535))
        return luaL_argerror(L, 2, "HCNetJoin: port out of range (1-65535)");
    // All Lua calls that can longjmp are done before any C++ object is created/assigned.
    ensureDefaultPeer(std::string(ip), static_cast<uint16_t>(pn));
    bool ok = g_socket.open(0);
    lua_pushboolean(L, ok);
    return 1;
}

// nil HCNetClose()
static int LuaHCNetClose(lua_State *L) {
    (void)L;
    g_socket.close();
    g_defaultPeerIp.clear();
    g_defaultPeerPort = 0;
    return 0;
}

// bool HCNetSend(data [, ip, port])
static int LuaHCNetSend(lua_State *L) {
    size_t len = 0;
    const char *data = luaL_checklstring(L, 1, &len);
    if (len > kMaxUdpPayload) {
        // Oversized datagram: refuse locally, return false (never reach sendto).
        lua_pushboolean(L, 0);
        return 1;
    }

    const char *ipArg = nullptr;
    if (!lua_isnoneornil(L, 2))
        ipArg = luaL_checkstring(L, 2);

    int port = 0;
    if (!lua_isnoneornil(L, 3)) {
        lua_Number pn = luaL_checknumber(L, 3);
        if (!(pn >= 1 && pn <= 65535))
            return luaL_argerror(L, 3, "HCNetSend: port out of range (1-65535)");
        port = static_cast<int>(pn);
    }

    // No Lua API call that can longjmp past this point: std::string objects are safe.
    std::string ip = ipArg ? std::string(ipArg) : g_defaultPeerIp;
    if (port == 0)
        port = g_defaultPeerPort;
    if (ip.empty() || port == 0) {
        lua_pushboolean(L, 0);
        return 1;
    }
    bool ok = g_socket.sendTo(ip, static_cast<uint16_t>(port), std::string(data, len));
    lua_pushboolean(L, ok);
    return 1;
}

// table HCNetPoll() -> { {data=, ip=, port=}, ... } | nil
static int LuaHCNetPoll(lua_State *L) {
    lua_newtable(L);
    int count = 0;
    const int kMaxPerCall = 64;
    HUdpPacket packet;
    while (count < kMaxPerCall && g_socket.recvFrom(packet)) {
        lua_newtable(L);

        lua_pushlstring(L, packet.data.data(), packet.data.size());
        lua_setfield(L, -2, "data");

        lua_pushlstring(L, packet.ip.data(), packet.ip.size());
        lua_setfield(L, -2, "ip");

        lua_pushinteger(L, packet.port);
        lua_setfield(L, -2, "port");

        lua_rawseti(L, -2, count + 1);
        count++;
    }
    if (count == 0)
        lua_pushnil(L);
    return 1;
}

// number HCNetTime() -> milliseconds since system boot (GetTickCount64)
static int LuaHCNetTime(lua_State *L) {
    lua_pushnumber(L, static_cast<lua_Number>(GetTickCount64()));
    return 1;
}

// number HCNetPort() -> local bound UDP port (0 when closed)
static int LuaHCNetPort(lua_State *L) {
    lua_pushinteger(L, static_cast<lua_Integer>(g_socket.localPort()));
    return 1;
}

// table HCNetIPs() -> array of local IPv4 strings
static int LuaHCNetIPs(lua_State *L) {
    lua_newtable(L);
    std::vector<std::string> ips = UdpSocket::localIPv4Addresses();
    for (size_t i = 0; i < ips.size(); ++i) {
        lua_pushlstring(L, ips[i].data(), ips[i].size());
        lua_rawseti(L, -2, static_cast<int>(i + 1));
    }
    return 1;
}

// nil HCMarkWorldReady() - disabled no-op since beta 1.0.5
static int LuaHCMarkWorldReady(lua_State *L) {
    (void)L;
    return 0;
}

static int LuaHCLog(lua_State *L) {
    size_t len = 0;
    const char *text = luaL_optlstring(L, 1, "", &len);
    BridgeLog(std::string(text, len));
    return 0;
}

// string|nil HCConfigText()
static int LuaHCConfigText(lua_State *L) {
    std::string text;
    if (!BridgeReadConfigText(text)) {
        lua_pushnil(L);
        return 1;
    }
    lua_pushlstring(L, text.data(), text.size());
    return 1;
}

// bool HCOverlayStart([visible=true])
static int LuaHCOverlayStart(lua_State *L) {
    bool visible = true;
    if (!lua_isnoneornil(L, 1))
        visible = lua_toboolean(L, 1) != 0;
    lua_pushboolean(L, OverlayStart(visible));
    return 1;
}

// nil HCOverlayStop()
static int LuaHCOverlayStop(lua_State *L) {
    (void)L;
    OverlayStop();
    return 0;
}

// bool HCOverlayShow([show=true])
static int LuaHCOverlayShow(lua_State *L) {
    bool show = true;
    if (!lua_isnoneornil(L, 1))
        show = lua_toboolean(L, 1) != 0;
    OverlayShow(show);
    lua_pushboolean(L, show);
    return 1;
}

// bool HCOverlayVisible()
static int LuaHCOverlayVisible(lua_State *L) {
    lua_pushboolean(L, OverlayIsVisible());
    return 1;
}

// table|nil HCOverlayPoll() -> { cmd=, host=, port= }
static int LuaHCOverlayPoll(lua_State *L) {
    OverlayCommand c;
    if (!OverlayPollCommand(c)) {
        lua_pushnil(L);
        return 1;
    }
    lua_newtable(L);
    lua_pushlstring(L, c.cmd.data(), c.cmd.size());
    lua_setfield(L, -2, "cmd");
    lua_pushlstring(L, c.host.data(), c.host.size());
    lua_setfield(L, -2, "host");
    lua_pushinteger(L, c.port);
    lua_setfield(L, -2, "port");
    return 1;
}

// nil HCOverlaySetConfig(host, port [, name])
static int LuaHCOverlaySetConfig(lua_State *L) {
    const char *host = luaL_optstring(L, 1, "127.0.0.1");
    lua_Number pn = luaL_optnumber(L, 2, 27015);
    const char *name = luaL_optstring(L, 3, "player");
    if (!(pn >= 0 && pn <= 65535))
        pn = 27015;
    OverlaySetConfig(std::string(host), static_cast<int>(pn), std::string(name));
    return 0;
}

// nil HCOverlaySetStatus(state, role, players, rttMs|nil, remote, logLine, localPort)
static int LuaHCOverlaySetStatus(lua_State *L) {
    const char *state = luaL_optstring(L, 1, "idle");
    const char *role = luaL_optstring(L, 2, "off");
    lua_Number players = luaL_optnumber(L, 3, 0);
    bool rttValid = !lua_isnoneornil(L, 4) && lua_isnumber(L, 4);
    lua_Number rtt = rttValid ? lua_tonumber(L, 4) : -1;
    const char *remote = luaL_optstring(L, 5, "");
    const char *logLine = luaL_optstring(L, 6, "");
    lua_Number localPort = luaL_optnumber(L, 7, 0);
    OverlaySetStatus(std::string(state), std::string(role), static_cast<int>(players), static_cast<double>(rtt),
                     rttValid, std::string(remote), std::string(logLine), static_cast<int>(localPort));
    return 0;
}

// string HCVersion()
static int LuaHCVersion(lua_State *L) {
    lua_pushstring(L, "HadesConnect bridge 1.1.0");
    return 1;
}

// bool HCInstallFrameHook() - disabled since beta 1.0.5, always returns false.
static int LuaHCInstallFrameHook(lua_State *L) {
    lua_pushboolean(L, 0);
    return 1;
}

// number HCFrameHookTicks() - disabled since beta 1.0.5, always returns 0.
static int LuaHCFrameHookTicks(lua_State *L) {
    lua_pushinteger(L, 0);
    return 1;
}

// string HCFrameHookStats() - disabled since beta 1.0.5, always returns "disabled".
static int LuaHCFrameHookStats(lua_State *L) {
    lua_pushstring(L, "disabled");
    return 1;
}

void RegisterHadesConnectBindings(lua_State *L) {
    static const luaL_Reg funcs[] = {
        {"NetHost", LuaHCNetHost},     {"NetJoin", LuaHCNetJoin},
        {"NetClose", LuaHCNetClose},   {"NetSend", LuaHCNetSend},
        {"NetPoll", LuaHCNetPoll},     {"NetTime", LuaHCNetTime},
        {"NetPort", LuaHCNetPort},     {"NetIPs", LuaHCNetIPs},
        {"Log", LuaHCLog},             {"ConfigText", LuaHCConfigText},
        {"Version", LuaHCVersion},     {"OverlayStart", LuaHCOverlayStart},
        {"OverlayStop", LuaHCOverlayStop}, {"OverlayShow", LuaHCOverlayShow},
        {"OverlayVisible", LuaHCOverlayVisible}, {"OverlayPoll", LuaHCOverlayPoll},
        {"OverlaySetStatus", LuaHCOverlaySetStatus}, {"OverlaySetConfig", LuaHCOverlaySetConfig},
        {"InstallFrameHook", LuaHCInstallFrameHook}, {"FrameHookTicks", LuaHCFrameHookTicks},
        {"FrameHookStats", LuaHCFrameHookStats}, {"MarkWorldReady", LuaHCMarkWorldReady},
        {nullptr, nullptr},
    };
    {
        static bool dummyReady = false;
        if (!dummyReady) {
            dummyReady = true;
            int ok = hc_useEngineDummy();
            BridgeLog(std::string("lua dummynode: ") + (ok ? "engine (shared)" : "own (fallback)"));
        }
    }
    lua_newtable(L);
    for (const luaL_Reg *r = funcs; r->name != nullptr; ++r) {
        lua_pushcfunction(L, r->func);
        lua_setfield(L, -2, r->name);
    }
    lua_setglobal(L, "HC");
}

void ShutdownHadesConnectBindings() {
    FrameHookUninstall();
    OverlayStop();
    g_socket.close();
    g_defaultPeerIp.clear();
    g_defaultPeerPort = 0;
    UdpSocketShutdownWinsock();
}
