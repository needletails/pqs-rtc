import Foundation
import Testing

@testable import PQSRTC

@Suite(.serialized)
struct PeerConnectionNotificationsTests {
    @Test
    func simpleCasesCarryExpectedValues() {
        let event = PeerConnectionNotifications.removedIceCandidates("conn", 7)
        switch event {
        case .removedIceCandidates(let connectionId, let count):
            #expect(connectionId == "conn")
            #expect(count == 7)
        default:
            Issue.record("Expected .removedIceCandidates")
        }
    }
}
