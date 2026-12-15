import Foundation

extension RTCSession {
    func essentialOutboundInFlightCount(for connectionId: String) -> Int {
        essentialOutboundInFlightCountByConnectionId[connectionId.normalizedConnectionId] ?? 0
    }

    /// Counts the offers, answers and key messages going out in a group call. Video makes
    /// room for them, and comes back once the last one is through.
    func noteEssentialOutbound(
        _ event: SfuSignalingUplinkYieldPolicy.Event,
        connectionId: String
    ) async {
        let connKey = connectionId.normalizedConnectionId
        let connection = await connectionManager.findConnection(with: connKey)
        guard isGroupOrConferenceSignalingLane(connectionId: connKey, call: connection?.call) else { return }
        let previous = essentialOutboundInFlightCount(for: connKey)
        let next = SfuSignalingUplinkYieldPolicy.nextEssentialInFlightCount(
            current: previous,
            event: event
        )
        essentialOutboundInFlightCountByConnectionId[connKey] = next == 0 ? nil : next
        guard SfuSignalingUplinkYieldPolicy.changesLimits(previousCount: previous, newCount: next),
              let connection, connection.call.supportsVideo else { return }
        applyVideoSenderTargets(cameraTargets(for: connection), connection: connection)
    }

    func isGroupOrConferenceSignalingLane(connectionId: String, call: Call? = nil) -> Bool {
        let connKey = connectionId.normalizedConnectionId
        let looksGroup = isGroupCallConnection(connKey)
            || call?.sharedCommunicationId.isGroupCall == true
            || connKey.isGroupCall
        guard looksGroup else { return false }
        if let call { return !Self.isTrueOneToOneSfuRoom(call: call) }
        return true
    }
}
