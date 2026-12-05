import Darwin
import Foundation
import Testing
@testable import VibeKitCore

/// `Network.isPortFree` must see every listener, and must not report a port as taken just because a server that
/// stopped a moment ago left connections in TIME_WAIT on it.
@Suite("Port free check", .serialized)
struct PortFreeTests {
    /// A listening TCP socket on `address`, with the port the system picked.
    private func listen(on address: sockaddr_storage) throws -> (fd: Int32, port: UInt16) {
        var address = address
        let family = Int32(address.ss_family)
        let length = socklen_t(address.ss_len)
        let fd = socket(family, SOCK_STREAM, 0)
        try #require(fd >= 0)
        if family == AF_INET6 {
            var only: Int32 = 1
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &only, socklen_t(MemoryLayout<Int32>.size))
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        try #require(bound == 0 && Darwin.listen(fd, 4) == 0)
        return (fd, port(of: fd))
    }

    private func port(of fd: Int32) -> UInt16 {
        var name = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        let isIPv6 = name.ss_family == UInt8(AF_INET6)
        return withUnsafePointer(to: &name) { pointer in
            isIPv6
                ? pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin6_port) }
                : pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
        }
    }

    private func ipv4(_ string: String, port: UInt16 = 0) -> sockaddr_storage {
        var storage = sockaddr_storage()
        withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { addr in
                addr.pointee.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.pointee.sin_family = sa_family_t(AF_INET)
                addr.pointee.sin_port = port.bigEndian
                inet_pton(AF_INET, string, &addr.pointee.sin_addr)
            }
        }
        return storage
    }

    /// Bind without SO_REUSEADDR, which is what the old check did and what a server that does not set it gets.
    private func plainBindError(_ address: sockaddr_storage) -> Int32 {
        var address = address
        let length = socklen_t(address.ss_len)
        let fd = socket(Int32(address.ss_family), SOCK_STREAM, 0)
        defer { close(fd) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        return result == 0 ? 0 : errno
    }

    @Test func portLeftInTimeWaitByAStoppedServerIsFree() throws {
        let listener = try listen(on: ipv4("127.0.0.1"))
        let port = listener.port
        let client = socket(AF_INET, SOCK_STREAM, 0)
        try #require(client >= 0)
        var target = ipv4("127.0.0.1", port: port)
        let connected = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(connected == 0)
        let accepted = accept(listener.fd, nil, nil)
        try #require(accepted >= 0)
        // The server closes first, as when it is stopped, so its side of the connection waits in TIME_WAIT on `port`.
        close(accepted)
        var byte: UInt8 = 0
        while read(client, &byte, 1) > 0 {}
        close(client)
        close(listener.fd)

        // Nothing listens any more, but a plain bind still fails: this is the state the check has to see through.
        try #require(plainBindError(ipv4("0.0.0.0", port: port)) == EADDRINUSE)
        // Loopback delivers the closing packets on another kernel thread. Under load the server's side can still be
        // in FIN_WAIT_2 for a moment, which does block a bind, before it reaches TIME_WAIT. TIME_WAIT lasts about
        // 30 seconds, so a second is plenty to settle while still being well inside it.
        var free = Network.isPortFree(port)
        for _ in 0..<20 where !free {
            usleep(50_000)
            free = Network.isPortFree(port)
        }
        #expect(free)
        #expect(plainBindError(ipv4("0.0.0.0", port: port)) == EADDRINUSE)
    }

    @Test func portHeldOnLoopbackIsNotFree() throws {
        let listener = try listen(on: ipv4("127.0.0.1"))
        defer { close(listener.fd) }
        #expect(!Network.isPortFree(listener.port))
    }

    @Test func portHeldOnAllIPv4AddressesIsNotFree() throws {
        let listener = try listen(on: ipv4("0.0.0.0"))
        defer { close(listener.fd) }
        #expect(!Network.isPortFree(listener.port))
    }

    @Test func portHeldOnOneInterfaceAddressIsNotFree() throws {
        // Like `vite --host 192.168.1.20`: bound to the Mac's network address only, not loopback or the wildcard.
        guard let address = Network.localAddresses().first else { return }
        let listener = try listen(on: ipv4(address))
        defer { close(listener.fd) }
        #expect(!Network.isPortFree(listener.port))
    }

    @Test func portHeldOnALinkLocalIPv6AddressIsNotFree() throws {
        // Every Mac has fe80::1 on lo0. Link-local addresses need their interface scope to bind at all.
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        hints.ai_family = AF_INET6
        hints.ai_socktype = SOCK_STREAM
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo("fe80::1%lo0", nil, &hints, &info) == 0, let found = info else { return }
        defer { freeaddrinfo(info) }
        var storage = sockaddr_storage()
        withUnsafeMutableBytes(of: &storage) { $0.copyMemory(from: UnsafeRawBufferPointer(start: found.pointee.ai_addr, count: Int(found.pointee.ai_addrlen))) }
        let listener = try listen(on: storage)
        defer { close(listener.fd) }
        #expect(!Network.isPortFree(listener.port))
    }
}
