import Foundation
import Testing

@testable import PQSRTC

/// Android keeps one `PeerConnection` slot on the shared `AndroidRTCClient`. If a call's teardown
/// is still pending (for example `.failed` awaits `didEnd` before `finishEndConnection`) when the
/// next call creates its PeerConnection, `initializeFactory` replaced the old one without closing
/// it, and every observer reported into whatever delegate was current, so the old PeerConnection's
/// ICE/CLOSED transitions arrived under the new connection id and ended it. The old call's
/// `cleanup(connection:)` then ran `resetPeerConnectionForRetry()`, which always reset the current
/// (new) PeerConnection. `AndroidRTCClient.swift` is `#if SKIP`, so this pins the source shape.
@Suite(.serialized)
struct AndroidStaleTeardownTests {
    @Test("Android call teardown resets and retires only the call's own PeerConnection")
    func callTeardownTargetsItsOwnPeerConnection() throws {
        let peer = try source("Sources/PQSRTC/RTCSession+PeerConnection.swift")
        // An untargeted reset or retire hits whatever PeerConnection is current: the next call's.
        #expect(!peer.contains("resetPeerConnectionForRetry()"), "a late call teardown resets the next call's PeerConnection")
        #expect(!peer.contains("retireCurrentNativePeerConnection()"), "a late media release retires the next call's PeerConnection")

        let cleanup = try SourceContract.sourceBody(of: "cleanup(connection: RTCConnection)", in: peer)
        #expect(cleanup.contains("resetPeerConnectionForRetry(connection.peerConnection)"))

        let release = try SourceContract.sourceBody(of: "releaseLocalMediaResourcesForCallEnding(connectionId", in: peer)
        #expect(release.contains("retireCurrentNativePeerConnection(connection.peerConnection)"))

        // Shutdown's own reset runs after finishEndConnection removed the connection, so it
        // takes the call's PeerConnection from before that.
        let shutdown = try SourceContract.sourceBody(of: "shutdown(\n        with call: Call?", in: peer)
        let own = try #require(shutdown.range(of: "findConnection(with: call.sharedCommunicationId)?.peerConnection"))
        let finish = try #require(shutdown.range(of: "await finishEndConnection(currentCall: call"))
        #expect(own.lowerBound < finish.lowerBound)
        #expect(shutdown.contains("resetPeerConnectionForRetry(ownPeerConnection)"))
    }

    private func source(_ relativePath: String) throws -> String {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: packageRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }
}
