//
//  AndroidCallMedia.swift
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

#if SKIP
import Foundation

/// A video track as the Kotlin views know it. The call behind it is Swift
/// (`EngineVideoTrack.surface`); two of these are the same track only when they are the same
/// object.
public final class AndroidVideoTrack: @unchecked Sendable {
    public let trackId: String
    // SKIP @nobridge
    internal let views: AndroidVideoViews = AndroidVideoViews()

    public init(trackId: String) {
        self.trackId = trackId
    }

    /// The track is over.
    public func end() {
        views.end()
    }
}

/// The call's camera, screen and video views on Android. The connection and its tracks are
/// Swift (`AndroidRTCClient`), which owns one of these and starts and stops it.
///
/// `source` is the number `AndroidMediaBridge` knows a video source by.
public final class AndroidCallMedia: @unchecked Sendable {
    private let lock = NSLock()
    private var eglBase: EglBase?
    private var camera: AndroidCameraCapture?
    /// Grows with every stop, so a start that a stop overtook sees it.
    private var cameraGeneration = 0
    private var startingCameraGeneration: Int? = nil
    private var screen: AndroidScreenCapture?
    private var screenGeneration = 0
    private var startingScreenGeneration: Int? = nil
    private var screenCaptureStartedHandler: ((Bool) -> Void)?
    private var screenProjectionStoppedHandler: (() -> Void)?
    /// Initialized renderers, released together at hangup.
    private var activeSurfaceRenderers: Set<SurfaceViewRenderer> = []

    public init() {}

    // MARK: - Camera

    /// Opens the camera and sends its pictures to `source`. It blocks while the camera is
    /// looked up, so it is not for the main thread. `generation` is `currentCameraGeneration`
    /// as it was when the start was asked for. False when there is no camera, or when a stop
    /// came first.
    public func startCamera(useFrontCamera: Bool, source: Int64, generation: Int) -> Bool {
        lock.lock()
        guard camera == nil, cameraGeneration == generation, startingCameraGeneration != generation else {
            lock.unlock()
            return false
        }
        startingCameraGeneration = generation
        lock.unlock()
        defer {
            lock.lock()
            if startingCameraGeneration == generation { startingCameraGeneration = nil }
            lock.unlock()
        }

        let started: AndroidCameraCapture
        do {
            let egl = ensureEglBase()
            guard let context = ProcessInfo.processInfo.androidContext else { return false }
            started = AndroidCameraCapture(context, egl, useFrontCamera, source)
            started.start()
        } catch {
            // SKIP INSERT: android.util.Log.e("AndroidCallMedia", "Camera capture did not start: ${error}")
            return false
        }

        // Hangup and relay fallback can stop the camera while it opens.
        lock.lock()
        let isCurrent = cameraGeneration == generation
        if isCurrent { camera = started }
        lock.unlock()
        if !isCurrent { started.stop() }
        return isCurrent
    }

    public func currentCameraGeneration() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return cameraGeneration
    }

    /// Returns once the camera is closed.
    public func stopCamera() {
        lock.lock()
        let stopped = camera
        camera = nil
        cameraGeneration += 1
        lock.unlock()
        stopped?.stop()
    }

    // MARK: - Screen

    public func setScreenCaptureLifecycleHandlers(
        onCaptureStarted: ((Bool) -> Void)?,
        onProjectionStopped: (() -> Void)?
    ) {
        lock.lock()
        screenCaptureStartedHandler = onCaptureStarted
        screenProjectionStoppedHandler = onProjectionStopped
        lock.unlock()
    }

    public func clearScreenCaptureLifecycleHandlers() {
        setScreenCaptureLifecycleHandlers(onCaptureStarted: nil, onProjectionStopped: nil)
    }

    /// Captures the screen with the consent the app left in `AndroidMediaProjectionResultHolder`
    /// and sends it to `source`. It waits for the foreground service, up to five seconds. The
    /// handler given to `setScreenCaptureLifecycleHandlers` hears how it went, unless a stop
    /// came first.
    public func startScreen(width: Int, height: Int, fps: Int, source: Int64, generation: Int) -> Bool {
        lock.lock()
        guard screen == nil, screenGeneration == generation, startingScreenGeneration != generation else {
            lock.unlock()
            return false
        }
        startingScreenGeneration = generation
        lock.unlock()
        defer {
            lock.lock()
            if startingScreenGeneration == generation { startingScreenGeneration = nil }
            lock.unlock()
        }

        var started: AndroidScreenCapture? = nil
        do {
            let egl = ensureEglBase()
            if let context = ProcessInfo.processInfo.androidContext,
               let consent = AndroidMediaProjectionResultHolder.consume(),
               AndroidScreenCaptureForeground.startAndAwaitReady(timeoutMs: 5000) {
                let capture = AndroidScreenCapture(context, egl, consent, width, height, fps, source) { [weak self] in
                    self?.screenProjectionStopped()
                }
                do {
                    capture.start()
                    started = capture
                } catch {
                    // SKIP INSERT: android.util.Log.e("AndroidCallMedia", "Screen capture did not start: ${error}")
                    capture.stop()
                }
            }
        } catch {
            // SKIP INSERT: android.util.Log.e("AndroidCallMedia", "Screen capture did not start: ${error}")
        }

        lock.lock()
        let isCurrent = screenGeneration == generation
        if isCurrent { screen = started }
        let handler = isCurrent ? screenCaptureStartedHandler : nil
        // A share that began after the stop needs the service this one started.
        let isServiceFree = screen == nil && startingScreenGeneration == generation
        lock.unlock()
        if !isCurrent { started?.stop() }
        if isServiceFree { AndroidScreenCaptureForeground.stopIfRunning() }
        handler?(started != nil)
        return isCurrent && started != nil
    }

    public func currentScreenGeneration() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return screenGeneration
    }

    private func screenProjectionStopped() {
        lock.lock()
        let handler = screenProjectionStoppedHandler
        lock.unlock()
        handler?()
    }

    /// Returns once the screen is no longer captured. The lifecycle handlers are forgotten.
    public func stopScreen() {
        lock.lock()
        let stopped = screen
        screen = nil
        screenGeneration += 1
        screenCaptureStartedHandler = nil
        screenProjectionStoppedHandler = nil
        lock.unlock()
        stopped?.stop()
        AndroidMediaProjectionResultHolder.clear()
        if stopped != nil { AndroidScreenCaptureForeground.stopIfRunning() }
    }

    // MARK: - Views

    /// The GL context every picture's texture is shared from.
    private func ensureEglBase() -> EglBase {
        lock.lock()
        defer { lock.unlock() }
        if let egl = eglBase { return egl }
        let created = EglBase.create()
        eglBase = created
        return created
    }

    /// Prepares a renderer, or only configures one that is ready. Compose treats an exception
    /// from a view factory as fatal, so failures are logged and the next update tries again.
    // SKIP @nobridge
    public func safelyInitializeSurfaceRenderer(_ renderer: SurfaceViewRenderer, mirror: Bool = false) -> Bool {
        lock.lock()
        let isReady = activeSurfaceRenderers.contains(renderer)
        lock.unlock()
        if isReady {
            AndroidRTCViewSupport.configureRenderer(renderer: renderer, mirror: mirror)
            return true
        }
        return initializeRenderer(renderer, mirror: mirror, releaseBeforeInit: true)
    }

    /// Prepares a renderer again after its `SurfaceView` changed size: a tile that shrinks
    /// from full screen to a grid cell otherwise keeps the old frame buffer, and stalls.
    // SKIP @nobridge
    public func reinitializeSurfaceRenderer(_ renderer: SurfaceViewRenderer, mirror: Bool = false) -> Bool {
        safeReleaseRenderer(renderer)
        return initializeRenderer(renderer, mirror: mirror, releaseBeforeInit: false)
    }

    private func initializeRenderer(_ renderer: SurfaceViewRenderer, mirror: Bool, releaseBeforeInit: Bool) -> Bool {
        do {
            AndroidRTCViewSupport.initializeSurfaceRenderer(
                renderer: renderer,
                eglBase: ensureEglBase(),
                mirror: mirror,
                releaseBeforeInit: releaseBeforeInit,
                logTag: "AndroidCallMedia"
            )
        } catch {
            AndroidRTCViewSupport.logSurfaceRendererInitFailure()
            return false
        }
        lock.lock()
        activeSurfaceRenderers.insert(renderer)
        lock.unlock()
        return true
    }

    public func safelyInitializeLocalPreview(_ view: AndroidPreviewCaptureView, mirror: Bool = false) -> Bool {
        do {
            view.initializePreview(eglBase: ensureEglBase(), mirror: mirror)
            return true
        } catch {
            AndroidRTCViewSupport.logSurfaceRendererInitFailure()
            return false
        }
    }

    /// Forgets a renderer without releasing it. False when it was not known.
    // SKIP @nobridge
    @discardableResult
    public func removeRendererIfTracked(_ renderer: SurfaceViewRenderer) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeSurfaceRenderers.contains(renderer) else { return false }
        activeSurfaceRenderers.remove(renderer)
        return true
    }

    // SKIP @nobridge
    public func safeReleaseRenderer(_ renderer: SurfaceViewRenderer) {
        removeRendererIfTracked(renderer)
        AndroidRTCViewSupport.releaseRenderer(renderer, "AndroidCallMedia")
    }

    /// Stops every renderer's drawing thread. The remote grid uses `cleanupOnDispose: false`,
    /// so at hangup nobody else does.
    public func releaseAllSurfaceRenderers() {
        lock.lock()
        let renderers = Array(activeSurfaceRenderers)
        activeSurfaceRenderers.removeAll()
        lock.unlock()
        for renderer in renderers {
            AndroidRTCViewSupport.releaseRenderer(renderer, "AndroidCallMedia")
        }
    }
}
#endif
