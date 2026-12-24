import Testing

@testable import PQSRTC

#if !os(Android)

@Suite(.serialized)
struct WebRTCStateWrappersTests {
    @Test
    func signalingStateDescriptionMapping() {
        #expect(RTCSignalingState.stable.description == "stable")
        #expect(RTCSignalingState.haveLocalOffer.description == "haveLocalOffer")
        #expect(RTCSignalingState.haveRemoteOffer.description == "haveRemoteOffer")
    }

    @Test
    func iceGatheringStateDescriptionMapping() {
        #expect(RTCIceGatheringState.new.description == "new")
        #expect(RTCIceGatheringState.gathering.description == "gathering")
        #expect(RTCIceGatheringState.complete.description == "complete")
    }

    @Test
    func iceConnectionStateDescriptionMapping() {
        #expect(RTCIceConnectionState.new.description == "new")
        #expect(RTCIceConnectionState.checking.description == "checking")
        #expect(RTCIceConnectionState.connected.description == "connected")
        #expect(RTCIceConnectionState.failed.description == "failed")
    }
}
#endif
