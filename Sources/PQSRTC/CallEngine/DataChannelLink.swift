//
//  DataChannelLink.swift
//  pqs-rtc
//
//  Copyright (c) 2026 NeedleTails Organization.
//
//  This project is licensed under the MIT License.
//
//  See the LICENSE file for more information.
//
//
//  This file is part of the PQSRTC SDK, which provides
//  Frame Encrypted VoIP Capabilities
//

import Foundation
import Logging
import SwiftRTC

/// A direct connection to one other device that carries data and nothing else: no sound, no
/// video, and no relay, so it opens only where the two devices can reach each other.
///
/// One side makes an offer and the other answers it. Each holds the addresses of its device, so
/// nothing more has to be exchanged.
public actor DataChannelLink {
    /// What the other device sent, in order. It ends when the connection is gone.
    public nonisolated let frames: AsyncStream<Data>

    private let received: AsyncStream<Data>.Continuation
    /// Ends when every address has been looked up.
    private let lookup: AsyncStream<Void>
    private let lookedUp: AsyncStream<Void>.Continuation
    private var candidates: [String] = []
    private let stunServers: [String]
    private let addresses: PeerConnection.Configuration.Addresses
    private let logger = Logger(label: "[DataChannelLink]", factory: { NeedleTailLogHandler(label: $0) })
    private var connection: PeerConnection?
    private var channel: DataChannel?
    private var isOpen = false
    private var isClosed = false
    private var readers: [Task<Void, Never>] = []

    /// - Parameter iceServers: the servers calls use. Only the STUN ones are asked, for this
    ///   device's public address, those known by name over DTLS (`SecureSTUN`); TURN servers
    ///   are left out.
    public init(iceServers: [String]) {
        self.init(iceServers: iceServers, addresses: .all)
    }

    /// - Parameter addresses: loopback in tests, which run on one machine.
    init(iceServers: [String], addresses: PeerConnection.Configuration.Addresses) {
        stunServers = iceServers.filter { url in
            let scheme = url.prefix { $0 != ":" }.lowercased()
            return scheme == "stun" || scheme == "stuns"
        }.map(SecureSTUN.url)
        self.addresses = addresses
        (frames, received) = AsyncStream.makeStream()
        (lookup, lookedUp) = AsyncStream.makeStream()
    }

    /// Starts the connection: what the other device has to `answer`.
    public func offer() async throws -> Data {
        let connection = try await connect()
        use(try await connection.createDataChannel(label: "messages"))
        return await withAddresses(try await connection.setLocalDescription())
    }

    /// Takes the other device's offer: what that device has to `accept`.
    public func answer(_ offer: Data) async throws -> Data {
        let connection = try await connect()
        try await connection.setRemoteDescription(.init(type: .offer, sdp: String(decoding: offer, as: UTF8.self)))
        return await withAddresses(try await connection.setLocalDescription())
    }

    /// Takes the other device's answer to this side's offer. The channel opens soon after.
    public func accept(_ answer: Data) async throws {
        guard let connection else { throw RTCEngineError.noOffer }
        try await connection.setRemoteDescription(.init(type: .answer, sdp: String(decoding: answer, as: UTF8.self)))
    }

    /// Sends `frame`, and throws when the channel isn't open.
    public func send(_ frame: Data) async throws {
        guard isOpen, let channel else { throw RTCEngineError.closed }
        try await channel.send(ByteBuffer(bytes: frame))
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        isOpen = false
        received.finish()
        lookedUp.finish()
        for reader in readers { reader.cancel() }
        readers = []
        await connection?.close()
    }

    /// `description` with the addresses found within two seconds. A STUN server that doesn't
    /// answer takes 40 seconds to give up on, and the other side has given up by then too.
    private func withAddresses(_ description: PeerConnection.Description) async -> Data {
        let limit = Task { [lookedUp] in
            try? await Task.sleep(for: .seconds(2))
            lookedUp.finish()
        }
        for await _ in lookup {}
        limit.cancel()
        // It has one section, so lines at its end belong to that. No more addresses follow.
        let lines = (candidates.map { "a=candidate:\($0)\r\n" } + ["a=end-of-candidates\r\n"])
            .filter { !description.sdp.contains($0) }
        return Data((description.sdp + lines.joined()).utf8)
    }

    private func connect() async throws -> PeerConnection {
        guard !isClosed, connection == nil else { throw RTCEngineError.closed }
        var configuration = PeerConnection.Configuration()
        configuration.addresses = addresses
        configuration.videoCodecs = []
        configuration.audioCodecs = []
        configuration.waitForCandidates = false
        configuration.logger = logger
        for server in stunServers {
            do {
                try await configuration.addICEServers([server])
            } catch {
                logger.warning("STUN server left out", metadata: ["url": "\(server)", "error": "\(error)"])
            }
        }
        guard !isClosed, connection == nil else { throw RTCEngineError.closed }
        let connection = try PeerConnection(configuration: configuration)
        self.connection = connection
        readers.append(Task { [weak self, events = connection.events] in
            for await event in events {
                switch event {
                case .localCandidate(let candidate): await self?.found(candidate)
                case .gatheringComplete: self?.lookedUp.finish()
                case .dataChannel(let channel): await self?.use(channel)
                case .connectionStateChanged(.failed), .connectionStateChanged(.closed): await self?.close()
                default: break
                }
            }
        })
        return connection
    }

    private func found(_ candidate: String) {
        candidates.append(candidate)
    }

    /// Reads `channel`: this side's own, or the one the other device made with its offer.
    private func use(_ channel: DataChannel) {
        guard self.channel == nil, !isClosed else {
            Task { await channel.close() }
            return
        }
        self.channel = channel
        readers.append(Task { [weak self, received] in
            for await event in channel.events {
                switch event {
                case .opened: await self?.opened()
                case .message(.binary(let bytes)): received.yield(Data(bytes.readableBytesView))
                case .message(.text): break
                case .closed: await self?.close()
                }
            }
        })
    }

    private func opened() {
        isOpen = !isClosed
    }
}
