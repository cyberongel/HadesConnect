#include "net_udp.h"
#include "bridge_paths.h"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#include <mswsock.h>

#include <cstring>
#include <mutex>

#if defined(_MSC_VER)
#pragma comment(lib, "ws2_32.lib")
#pragma comment(lib, "iphlpapi.lib")
#endif

#ifndef INVALID_SOCKET
#define INVALID_SOCKET ((SOCKET)(~0))
#endif

static bool g_wsaStarted = false;

// --- Peer host cache (hostname -> IPv4) ------------------------------------
// Numeric IPv4 literals never touch this cache. Hostnames are resolved with
// getaddrinfo(AF_INET, SOCK_DGRAM) and cached so 20 Hz sends do not re-query DNS
// or spam the log; a failed lookup is cached briefly and logged once per attempt.
namespace {
struct PeerResolveCache {
    std::string host;
    sockaddr_in addr{};
    bool ok = false;
    ULONGLONG resolvedAt = 0;
    ULONGLONG failedAt = 0;
};
const ULONGLONG kResolveOkTtlMs = 60000;
const ULONGLONG kResolveFailTtlMs = 10000;
std::mutex g_peerResolveMutex;
PeerResolveCache g_peerResolveCache;
} // namespace

static bool resolvePeerAddr(const std::string &host, sockaddr_in &out) {
    if (host.empty())
        return false;
    out = sockaddr_in{};
    out.sin_family = AF_INET;
    if (inet_pton(AF_INET, host.c_str(), &out.sin_addr) == 1)
        return true;

    const ULONGLONG now = GetTickCount64();
    std::lock_guard<std::mutex> lock(g_peerResolveMutex);
    if (g_peerResolveCache.host == host) {
        if (g_peerResolveCache.ok) {
            if (now - g_peerResolveCache.resolvedAt < kResolveOkTtlMs) {
                out = g_peerResolveCache.addr;
                return true;
            }
        } else if (now - g_peerResolveCache.failedAt < kResolveFailTtlMs) {
            return false;
        }
    }

    addrinfo hints{};
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_DGRAM;
    hints.ai_protocol = IPPROTO_UDP;
    addrinfo *res = nullptr;
    int rc = getaddrinfo(host.c_str(), nullptr, &hints, &res);
    bool ok = false;
    if (rc == 0 && res != nullptr) {
        for (addrinfo *ai = res; ai != nullptr; ai = ai->ai_next) {
            if (ai->ai_family == AF_INET && ai->ai_addr != nullptr && ai->ai_addrlen >= sizeof(sockaddr_in)) {
                out = *reinterpret_cast<sockaddr_in *>(ai->ai_addr);
                out.sin_family = AF_INET;
                out.sin_port = 0;
                ok = true;
                break;
            }
        }
    }
    if (res != nullptr)
        freeaddrinfo(res);

    g_peerResolveCache.host = host;
    g_peerResolveCache.ok = ok;
    g_peerResolveCache.resolvedAt = now;
    g_peerResolveCache.failedAt = now;
    if (ok) {
        g_peerResolveCache.addr = out;
        char ipText[INET_ADDRSTRLEN] = {0};
        inet_ntop(AF_INET, &out.sin_addr, ipText, sizeof(ipText));
        BridgeLog("UdpSocket: resolved host '" + host + "' -> " + ipText);
    } else {
        BridgeLog("UdpSocket: failed to resolve host '" + host + "' (getaddrinfo=" + std::to_string(rc) + ")");
    }
    return ok;
}

static bool ensureWinsock() {
    if (g_wsaStarted)
        return true;
    WSADATA wsa{};
    if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0)
        return false;
    g_wsaStarted = true;
    return true;
}

void UdpSocketShutdownWinsock() {
    if (g_wsaStarted) {
        WSACleanup();
        g_wsaStarted = false;
    }
}

UdpSocket::UdpSocket() : sock_(static_cast<uintptr_t>(INVALID_SOCKET)) {}

UdpSocket::~UdpSocket() { close(); }

bool UdpSocket::isOpen() const {
    return sock_ != static_cast<uintptr_t>(INVALID_SOCKET);
}

bool UdpSocket::open(uint16_t port) {
    close();
    if (!ensureWinsock())
        return false;

    SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (s == INVALID_SOCKET)
        return false;

    // Exclusive bind: a second socket (same or other process) binding the same port fails
    // with WSAEADDRINUSE instead of silently sharing the port and splitting datagrams.
    BOOL exclusive = TRUE;
    if (setsockopt(s, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, reinterpret_cast<const char *>(&exclusive),
                   sizeof(exclusive)) == SOCKET_ERROR) {
        closesocket(s);
        return false;
    }

    // Do not let ICMP port-unreachable queue WSAECONNRESET on this socket.
    BOOL reportReset = FALSE;
    DWORD bytesReturned = 0;
    WSAIoctl(s, SIO_UDP_CONNRESET, &reportReset, sizeof(reportReset), nullptr, 0, &bytesReturned, nullptr,
             nullptr);

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(port);

    if (bind(s, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) == SOCKET_ERROR) {
        closesocket(s);
        return false;
    }

    u_long nonBlocking = 1;
    if (ioctlsocket(s, FIONBIO, &nonBlocking) == SOCKET_ERROR) {
        closesocket(s);
        return false;
    }

    sock_ = static_cast<uintptr_t>(s);
    return true;
}

void UdpSocket::close() {
    if (isOpen()) {
        closesocket(static_cast<SOCKET>(sock_));
        sock_ = static_cast<uintptr_t>(INVALID_SOCKET);
    }
}

uint16_t UdpSocket::localPort() const {
    if (!isOpen())
        return 0;
    sockaddr_in addr{};
    int len = sizeof(addr);
    if (getsockname(static_cast<SOCKET>(sock_), reinterpret_cast<sockaddr *>(&addr), &len) == SOCKET_ERROR)
        return 0;
    return ntohs(addr.sin_port);
}

bool UdpSocket::sendTo(const std::string &ip, uint16_t port, const std::string &data) {
    if (!isOpen())
        return false;
    if (data.size() > kMaxUdpPayload)
        return false;
    sockaddr_in addr{};
    if (!resolvePeerAddr(ip, addr))
        return false;
    addr.sin_port = htons(port);

    int sent = sendto(static_cast<SOCKET>(sock_), data.data(), static_cast<int>(data.size()), 0,
                      reinterpret_cast<sockaddr *>(&addr), sizeof(addr));
    return sent == static_cast<int>(data.size());
}

bool UdpSocket::recvFrom(HUdpPacket &out) {
    if (!isOpen())
        return false;
    for (;;) {
        char buffer[kMaxUdpPayload];
        sockaddr_in from{};
        int fromLen = sizeof(from);
        int received = recvfrom(static_cast<SOCKET>(sock_), buffer, static_cast<int>(sizeof(buffer)), 0,
                                reinterpret_cast<sockaddr *>(&from), &fromLen);
        if (received > 0) {
            char ipText[INET_ADDRSTRLEN] = {0};
            inet_ntop(AF_INET, &from.sin_addr, ipText, sizeof(ipText));
            out.ip = ipText;
            out.port = ntohs(from.sin_port);
            out.data.assign(buffer, static_cast<size_t>(received));
            return true;
        }
        if (received == 0)
            continue; // empty datagram: discard, keep draining queued datagrams
        int err = WSAGetLastError();
        if (err == WSAECONNRESET || err == WSAEMSGSIZE)
            continue; // ICMP reset / oversize datagram: skip, keep draining queued datagrams
        return false; // WSAEWOULDBLOCK or a real socket error
    }
}

std::vector<std::string> UdpSocket::localIPv4Addresses() {
    std::vector<std::string> result;
    if (!ensureWinsock())
        return result;

    ULONG bufferSize = 16 * 1024;
    std::vector<unsigned char> buffer(bufferSize);
    PIP_ADAPTER_ADDRESSES addrs = reinterpret_cast<PIP_ADAPTER_ADDRESSES>(buffer.data());
    ULONG flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER;
    ULONG status = GetAdaptersAddresses(AF_INET, flags, nullptr, addrs, &bufferSize);
    if (status == ERROR_BUFFER_OVERFLOW) {
        buffer.resize(bufferSize);
        addrs = reinterpret_cast<PIP_ADAPTER_ADDRESSES>(buffer.data());
        status = GetAdaptersAddresses(AF_INET, flags, nullptr, addrs, &bufferSize);
    }
    if (status != NO_ERROR)
        return result;

    for (PIP_ADAPTER_ADDRESSES cur = addrs; cur != nullptr; cur = cur->Next) {
        if (cur->OperStatus != IfOperStatusUp)
            continue;
        if (cur->IfType == IF_TYPE_SOFTWARE_LOOPBACK)
            continue;
        for (PIP_ADAPTER_UNICAST_ADDRESS ua = cur->FirstUnicastAddress; ua != nullptr; ua = ua->Next) {
            if (ua->Address.lpSockaddr == nullptr || ua->Address.lpSockaddr->sa_family != AF_INET)
                continue;
            sockaddr_in *sin = reinterpret_cast<sockaddr_in *>(ua->Address.lpSockaddr);
            char text[INET_ADDRSTRLEN] = {0};
            if (inet_ntop(AF_INET, &sin->sin_addr, text, sizeof(text)) != nullptr) {
                std::string s(text);
                if (s.rfind("127.", 0) != 0 && s != "0.0.0.0") {
                    bool dup = false;
                    for (const auto &existing : result)
                        if (existing == s)
                            dup = true;
                    if (!dup)
                        result.push_back(s);
                }
            }
        }
    }
    return result;
}
