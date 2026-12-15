//
//  RTCSession+AndroidAdaptiveVideo.swift
//  pqs-rtc
//
//  Adaptive SFU video sender caps for Android.
//

#if os(Android)
import Foundation

extension RTCSession {
    func startAdaptiveVideoSendIfNeeded(connectionId: String) async {
        let normalizedId = connectionId.trimmingCharacters(in: .whitespacesAndNewlines).normalizedConnectionId
        guard !normalizedId.isEmpty else { return }

        if let existing = adaptiveVideoSendTasksByConnectionId[normalizedId], !existing.isCancelled {
            return
        }

        guard let connection = await connectionManager.findConnection(with: normalizedId) else { return }
        guard connectsToServer(connection) else { return }
        guard connection.call.supportsVideo else { return }

        logger.log(level: .info, message: "Starting adaptive video send loop (Android) for connectionId=\(normalizedId)")

        let task = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                guard let current = await self.connectionManager.findConnection(with: normalizedId) else { break }
                if !current.call.supportsVideo { break }

                let network = await self.rtcClient.getAdaptiveNetworkStats()
                let targets = await self.cameraTargets(for: current, availableOutgoingBps: network.availableOutgoingBitrateBps)
                await self.applyVideoSenderTargets(targets, connection: current)

                let quality: RTCNetworkQuality
                if let available = network.availableOutgoingBitrateBps {
                    if available < 150_000 {
                        quality = .veryPoor
                    } else if available < 300_000 {
                        quality = .poor
                    } else if available < 700_000 {
                        quality = .fair
                    } else if available < 1_500_000 {
                        quality = .good
                    } else {
                        quality = .excellent
                    }
                } else {
                    quality = .poor
                }

                await self.emitNetworkQualityUpdateIfNeeded(
                    connectionId: normalizedId,
                    quality: quality,
                    availableOutgoingBitrateBps: network.availableOutgoingBitrateBps.map { Int($0) },
                    availableIncomingBitrateBps: network.availableIncomingBitrateBps.map { Int($0) },
                    rttMs: network.currentRttSeconds.map { Int($0 * 1000.0) },
                    appliedVideoMaxBitrateBps: targets.maxBitrateBps,
                    appliedVideoMaxFramerate: targets.maxFramerate,
                    nowUptimeNs: DispatchTime.now().uptimeNanoseconds
                )

                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }

        adaptiveVideoSendTasksByConnectionId[normalizedId] = task
    }

    func stopAdaptiveVideoSend(connectionId: String) {
        let normalizedId = connectionId.trimmingCharacters(in: .whitespacesAndNewlines).normalizedConnectionId
        if let task = adaptiveVideoSendTasksByConnectionId.removeValue(forKey: normalizedId) {
            task.cancel()
        }
        adaptiveVideoLastAppliedByConnectionId.removeValue(forKey: normalizedId)
    }
}
#endif
