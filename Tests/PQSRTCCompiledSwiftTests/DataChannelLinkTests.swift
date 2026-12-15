#if !os(Android)
import Foundation
import SwiftRTC
import Testing
@testable import PQSRTC

/// Two links over this machine's own network.
@Suite(.serialized)
struct DataChannelLinkTests {
    @Test("frames go both ways in order, small and large, and none before the channel is open")
    func carriesFrames() async throws {
        let alice = DataChannelLink(iceServers: [], addresses: .loopback)
        let bob = DataChannelLink(iceServers: [], addresses: .loopback)
        await #expect(throws: (any Error).self) { try await alice.send(Data("too early".utf8)) }
        let answer = try await bob.answer(alice.offer())
        await #expect(throws: (any Error).self) { try await alice.send(Data("still too early".utf8)) }
        try await alice.accept(answer)

        let large = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0) })
        try await send(Data("one".utf8), on: alice)
        try await alice.send(large)
        try await alice.send(Data("three".utf8))
        #expect(await next(3, from: bob) == [Data("one".utf8), large, Data("three".utf8)])
        try await send(Data("back".utf8), on: bob)
        #expect(await next(1, from: alice) == [Data("back".utf8)])
        await alice.close()
        await bob.close()
    }

    @Test("when one side closes, the other's frames end and sending fails")
    func closes() async throws {
        let alice = DataChannelLink(iceServers: [], addresses: .loopback)
        let bob = DataChannelLink(iceServers: [], addresses: .loopback)
        try await alice.accept(try await bob.answer(alice.offer()))
        try await send(Data("hello".utf8), on: alice)
        #expect(await next(1, from: bob).count == 1)

        await bob.close()
        #expect(await next(1, from: alice).isEmpty)
        await #expect(throws: (any Error).self) { try await alice.send(Data("gone".utf8)) }
        await #expect(throws: (any Error).self) { _ = try await alice.offer() }
        await alice.close()
    }

    @Test("sound and video the other side offers are refused")
    func refusesMedia() async throws {
        var configuration = PeerConnection.Configuration()
        configuration.addresses = .loopback
        let caller = try PeerConnection(configuration: configuration)
        _ = try await caller.addTransceiver(.audio)
        _ = try await caller.addTransceiver(.video)
        _ = try await caller.createDataChannel(label: "messages")
        let offer = try await caller.setLocalDescription().sdp
        #expect(offer.contains("m=audio ") && !offer.contains("m=audio 0 "))

        let bob = DataChannelLink(iceServers: [], addresses: .loopback)
        let answer = String(decoding: try await bob.answer(Data(offer.utf8)), as: UTF8.self)
        #expect(answer.contains("m=audio 0 "))
        #expect(answer.contains("m=video 0 "))
        #expect(answer.contains("m=application ") && !answer.contains("m=application 0 "))
        await bob.close()
        await caller.close()
    }

    /// A relayed message would pass through our server anyway, so a TURN server is never asked.
    @Test("a STUN server is asked for the public address, a TURN server never is", arguments: ["stun", "turn"])
    func asksOnlySTUN(scheme: String) async throws {
        let server = try UDPListener()
        let link = DataChannelLink(iceServers: ["\(scheme):127.0.0.1:\(server.port)"], addresses: .loopback)
        let offer = Task { try await link.offer() }
        if scheme == "stun" {
            #expect(await server.isAsked(within: 5))
        } else {
            let text = String(decoding: try await offer.value, as: UTF8.self)
            #expect(text.contains(" typ host") && !text.contains(" typ relay"))
            #expect(await !server.isAsked(within: 1))
        }
        await link.close()
        _ = try? await offer.value
    }

    /// A lookup in clear would show anyone on the path that this device is about to talk to
    /// another, and anyone there could answer it with a false address.
    @Test("a STUN server known by name is asked over DTLS, never in clear")
    func asksANamedServerOverDTLS() async throws {
        let server = try UDPListener()
        let link = DataChannelLink(iceServers: ["stun:localhost:\(server.port)"], addresses: .loopback)
        let offer = Task { try await link.offer() }
        let first = try #require(await server.firstByte(within: 5))
        // A DTLS record starts with 20 to 63, a STUN message with 0 to 3 (RFC 7983).
        #expect((20...63).contains(first))
        await link.close()
        _ = try? await offer.value
    }

    /// The other side gives up after 40 seconds, which is what the search for addresses takes
    /// when the server is down, or out of reach from one of the device's addresses.
    @Test("a STUN server that doesn't answer holds neither side up")
    func silentSTUN() async throws {
        let server = try UDPListener()
        let alice = DataChannelLink(iceServers: ["stun:127.0.0.1:\(server.port)"], addresses: .loopback)
        let bob = DataChannelLink(iceServers: ["stun:127.0.0.1:\(server.port)"], addresses: .loopback)
        let start = ContinuousClock.now
        let offer = try await alice.offer(), answer = try await bob.answer(offer)
        #expect(ContinuousClock.now - start < .seconds(8))
        for description in [offer, answer] {
            let lines = String(decoding: description, as: UTF8.self).split(whereSeparator: \.isNewline)
            #expect(lines.contains { $0.hasPrefix("a=candidate:") && $0.contains(" typ host") })
            #expect(Set(lines.filter { $0.hasPrefix("a=candidate:") }).count == lines.filter { $0.hasPrefix("a=candidate:") }.count)
            #expect(lines.filter { $0 == "a=end-of-candidates" }.count == 1)
        }
        try await alice.accept(answer)
        try await send(Data("hello".utf8), on: alice)
        #expect(await next(1, from: bob) == [Data("hello".utf8)])
        await alice.close()
        await bob.close()
    }

    /// Sends once the channel is open.
    private func send(_ frame: Data, on link: DataChannelLink) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while true {
            do { return try await link.send(frame) } catch where ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    /// The next `count` frames, or fewer when they end or 15 seconds pass.
    private func next(_ count: Int, from link: DataChannelLink) async -> [Data] {
        let reading = Task {
            var frames: [Data] = []
            for await frame in link.frames {
                frames.append(frame)
                if frames.count == count { break }
            }
            return frames
        }
        let limit = Task { try await Task.sleep(for: .seconds(15)); reading.cancel() }
        defer { limit.cancel() }
        return await reading.value
    }
}

/// A UDP port that answers nothing and tells whether anything came.
private final class UDPListener: Sendable {
    let port: UInt16
    private let socket: Int32

    init() throws {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        self.socket = socket
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                bind(socket, address, length) == 0 && getsockname(socket, address, &length) == 0
            }
        }
        guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
        port = UInt16(bigEndian: address.sin_port)
        _ = fcntl(socket, F_SETFL, O_NONBLOCK)
    }

    deinit { Darwin.close(socket) }

    func isAsked(within seconds: Double) async -> Bool {
        await firstByte(within: seconds) != nil
    }

    /// The first octet of the first datagram that comes.
    func firstByte(within seconds: Double) async -> UInt8? {
        let deadline = ContinuousClock.now + .seconds(seconds)
        var byte: UInt8 = 0
        while ContinuousClock.now < deadline {
            if recv(socket, &byte, 1, 0) >= 0 { return byte }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }
}
#endif
