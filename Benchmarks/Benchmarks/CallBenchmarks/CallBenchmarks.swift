import Benchmark
import Foundation
import NIOCore
@testable import PQSRTC
import SwiftRTC

private struct WrongFrame: Error {}

let benchmarks: @Sendable () -> Void = {
    Benchmark.defaultConfiguration = .init(metrics: [.wallClock, .cpuTotal, .mallocCountTotal], maxDuration: .seconds(5))

    // One sound is 20 ms of speech. The pictures are an ordinary one, and a whole one as after a loss.
    for (name, size) in [("sound", 160), ("picture", 6_000), ("whole picture", 60_000)] {
        let frame = ByteBuffer(repeating: 7, count: size)

        Benchmark("Seal a \(name)", configuration: .init(scalingFactor: .kilo)) { benchmark in
            let (sender, _) = try cryptors()
            benchmark.startMeasurement()
            for _ in benchmark.scaledIterations { blackHole(try sender.seal(frame)) }
        }

        Benchmark("Open a \(name)", configuration: .init(scalingFactor: .kilo)) { benchmark in
            let (sender, receiver) = try cryptors()
            guard try receiver.open(try sender.seal(frame)) == frame else { throw WrongFrame() }
            let sealed = try benchmark.scaledIterations.map { _ in try sender.seal(frame) }
            benchmark.startMeasurement()
            for frame in sealed { blackHole(try receiver.open(frame)) }
        }
    }

    Benchmark("Move a frame key on") { benchmark in
        let keys = EngineFrameCryptorKeyProvider(ratchetSalt: salt, ratchetWindowSize: 8, sharedKeyMode: false,
                                                 failureTolerance: 32, keyRingSize: 16)
        keys.setKey(Data(repeating: 1, count: 32), with: 0, forParticipant: "alice")
        benchmark.startMeasurement()
        guard keys.ratchetKey("alice", with: 0).count == 32 else { throw WrongFrame() }
    }

    Benchmark("Connect a call") { benchmark in
        let call = OpenCall()
        defer { call.close() }
        benchmark.startMeasurement()
        try await call.connect()
        benchmark.stopMeasurement()
    }
}

private let salt = Data("salt".utf8)

/// Alice's sender and Bob's receiver for it, with the cipher and salt every call uses.
private func cryptors() throws -> (sender: FrameCryptor, receiver: FrameCryptor) {
    func keys() throws -> FrameKeyProvider {
        let keys = try FrameKeyProvider(cipherSuite: EngineFrameCryptorKeyProvider.cipherSuite, libwebrtcSalt: Array(salt))
        try keys.setKey(Array(repeating: 1, count: 32), slot: 0, participant: "alice")
        return keys
    }
    return (FrameCryptor(.sender, participant: "alice", keyProvider: try keys()),
            FrameCryptor(.receiver, participant: "alice", keyProvider: try keys()))
}
