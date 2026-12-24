import Testing

@testable import PQSRTC

#if !os(Android)

@Suite(.serialized)
struct WebRTCStateWrappersTests {
    @Test
    func signalingStateDescriptionMapping() {
        #expect(EngineSignalingState.stable.description == "stable")
        #expect(EngineSignalingState.haveLocalOffer.description == "haveLocalOffer")
        #expect(EngineSignalingState.haveRemoteOffer.description == "haveRemoteOffer")
    }

    @Test
    func iceGatheringStateDescriptionMapping() {
        #expect(EngineIceGatheringState.new.description == "new")
        #expect(EngineIceGatheringState.gathering.description == "gathering")
        #expect(EngineIceGatheringState.complete.description == "complete")
    }

    @Test
    func iceConnectionStateDescriptionMapping() {
        #expect(EngineIceConnectionState.new.description == "new")
        #expect(EngineIceConnectionState.checking.description == "checking")
        #expect(EngineIceConnectionState.connected.description == "connected")
        #expect(EngineIceConnectionState.failed.description == "failed")
    }
}
#endif
