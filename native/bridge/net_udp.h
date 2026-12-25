// Minimal non-blocking UDP transport for HadesConnect (Winsock2).
#pragma once

#include <cstdint>
#include <string>
#include <vector>

// Largest UDP payload handled by the bridge (matches the receive buffer).
static const size_t kMaxUdpPayload = 4096;

struct HUdpPacket {
    std::string data;
    std::string ip;
    uint16_t port = 0;
};

class UdpSocket {
  public:
    UdpSocket();
    ~UdpSocket();

    UdpSocket(const UdpSocket &) = delete;
    UdpSocket &operator=(const UdpSocket &) = delete;

    // Opens a non-blocking UDP socket bound exclusively to 0.0.0.0:port.
    // port==0 picks an ephemeral port. Fails when another socket owns the port.
    bool open(uint16_t port);
    void close();
    bool isOpen() const;

    uint16_t localPort() const;

    // Sends one datagram to ip:port. "ip" may be an IPv4 literal or a hostname (resolved
    // via getaddrinfo, cached). Returns false on resolve/socket error or when data exceeds
    // kMaxUdpPayload.
    bool sendTo(const std::string &ip, uint16_t port, const std::string &data);

    // Non-blocking receive. Returns false when no datagram is queued. ICMP reset and
    // oversized-datagram notifications are skipped so queued datagrams are not delayed.
    bool recvFrom(HUdpPacket &out);

    // Enumerates IPv4 addresses of this host (for the "share this address" hint).
    static std::vector<std::string> localIPv4Addresses();

  private:
    uintptr_t sock_; // SOCKET (INVALID_SOCKET when closed)
};

// Releases the Winsock reference taken by the first successful open().
void UdpSocketShutdownWinsock();
