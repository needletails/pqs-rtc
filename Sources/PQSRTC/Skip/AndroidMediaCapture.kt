package pqsrtc.module

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.NoiseSuppressor
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Process
import android.util.Log
import android.util.Range
import android.view.Display
import android.view.Surface
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.ConcurrentHashMap
import kotlin.concurrent.thread

// The devices of a call: camera, screen, microphone and speaker.

/**
 * Where the devices and views meet the calls, which are Swift (`AndroidMediaBridge.swift`).
 * Pictures and sound cross as direct memory that is the other side's only during the call.
 */
object AndroidMediaBridge {
    /** An upright picture as [PictureReader] lays it out, for the video source [source]. */
    @JvmStatic
    external fun capturedPicture(source: Long, memory: ByteBuffer, stride: Int, width: Int, height: Int, timestampNs: Long)

    /** [count] 16-bit samples of one channel. */
    @JvmStatic
    external fun capturedSound(memory: ByteBuffer, count: Int, sampleRate: Int, timestampNs: Long)

    /** Where Swift writes the next I420 picture for [track]; null when nothing shows it. */
    @JvmStatic
    fun pictureMemory(track: AndroidVideoTrack, width: Int, height: Int): ByteBuffer? = track.views.memory(width, height)

    @JvmStatic
    fun showPicture(track: AndroidVideoTrack, memory: ByteBuffer, width: Int, height: Int, timestampNs: Long) =
        track.views.show(memory, width, height, timestampNs)

    private val players = ConcurrentHashMap<Long, SpeakerPlayer>()
    private var microphone: Microphone? = null

    @JvmStatic
    fun playSound(player: Long, memory: ByteBuffer, sampleRate: Int, channels: Int) =
        players.getOrPut(player) { SpeakerPlayer() }.play(memory, sampleRate, channels)

    @JvmStatic
    fun closePlayer(player: Long) {
        players.remove(player)?.close()
    }

    @JvmStatic
    @Synchronized
    fun startMicrophone() {
        if (microphone == null) microphone = Microphone()
    }

    @JvmStatic
    @Synchronized
    fun stopMicrophone() {
        microphone?.close()
        microphone = null
    }
}

/** The views that show a track. Pictures live in memory that is used again once every view is done with them. */
internal class AndroidVideoViews {
    private val lock = Any()
    private val sinks = ArrayList<VideoSink>()
    private val free = ArrayList<ByteBuffer>()

    @Volatile
    var isLive = true
        private set

    fun add(sink: VideoSink) = synchronized(lock) {
        if (!sinks.contains(sink)) sinks.add(sink)
    }

    fun remove(sink: VideoSink) = synchronized(lock) {
        sinks.remove(sink)
        if (sinks.isEmpty()) free.clear()
    }

    /** The track is over: it never shows a picture again. */
    fun end() {
        isLive = false
    }

    fun memory(width: Int, height: Int): ByteBuffer? = synchronized(lock) {
        if (sinks.isEmpty()) return null
        val bytes = width * height + (width + 1) / 2 * ((height + 1) / 2) * 2
        free.removeAll { it.capacity() != bytes }
        return free.removeLastOrNull() ?: ByteBuffer.allocateDirect(bytes)
    }

    fun show(memory: ByteBuffer, width: Int, height: Int, timestampNs: Long) {
        val buffer = VideoFrame.I420Buffer(width, height, memory) {
            synchronized(lock) { if (sinks.isNotEmpty()) free.add(memory) }
        }
        val frame = VideoFrame(buffer, 0, timestampNs)
        for (sink in synchronized(lock) { sinks.toTypedArray() }) sink.onFrame(frame)
        frame.release()
    }
}

/** Gives a captured picture to the calls. Runs on the GL thread that owns [reader]. */
private fun send(picture: VideoFrame.TextureBuffer, rotation: Int, reader: PictureReader, source: Long) {
    val memory = reader.read(picture, rotation)
    AndroidMediaBridge.capturedPicture(source, memory, reader.stride, reader.width, reader.height, System.nanoTime())
}

/** The camera, at the fixed rate the call sends, shown in the local preview and sent to [source]. */
internal class AndroidCameraCapture(context: Context, shared: EglBase, useFrontCamera: Boolean, private val source: Long) {
    private val manager = context.getSystemService(Context.CAMERA_SERVICE) as CameraManager
    private val displays = context.getSystemService(Context.DISPLAY_SERVICE) as DisplayManager
    private val cameraId: String
    private val characteristics: CameraCharacteristics
    private val isFrontFacing: Boolean
    private val sensorOrientation: Int
    private val width: Int
    private val height: Int
    private val texture: CaptureTexture

    // On the texture's thread only.
    private val softener = AppearanceSoftener()
    private var surface: Surface? = null
    private var device: CameraDevice? = null
    private var attempts = 0
    private var isOpening = false
    private var isStopped = false

    init {
        val wanted = if (useFrontCamera) CameraCharacteristics.LENS_FACING_FRONT else CameraCharacteristics.LENS_FACING_BACK
        val ids = manager.cameraIdList
        cameraId = ids.firstOrNull { manager.getCameraCharacteristics(it).get(CameraCharacteristics.LENS_FACING) == wanted }
            ?: ids.firstOrNull() ?: throw IllegalStateException("No camera available")
        characteristics = manager.getCameraCharacteristics(cameraId)
        isFrontFacing = characteristics.get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_FRONT
        sensorOrientation = characteristics.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 0

        // The largest picture up to 720p, wider than tall. Sender limits scale it down when the
        // network or the processor needs it.
        val sizes = characteristics.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
            ?.getOutputSizes(android.graphics.SurfaceTexture::class.java).orEmpty().toList()
        val candidates = sizes.filter { it.width * it.height <= 1280 * 720 }.ifEmpty { sizes }
        val size = candidates.filter { it.width > it.height }.maxByOrNull { it.width * it.height }
            ?: candidates.maxByOrNull { it.width * it.height } ?: throw IllegalStateException("No suitable video format found")
        width = size.width
        height = size.height
        texture = CaptureTexture.create("CameraCapture", shared.eglBaseContext)
            ?: throw IllegalStateException("No GL context for the camera")
        AndroidCaptureUIPreferenceCache.refreshFromStoredPreferences()
    }

    fun start() {
        AndroidRTCViewSupport.logD(TAG, "Starting camera capture: ${width}x$height@${AndroidRTCViewSupport.LOCAL_CAMERA_CAPTURE_FPS}fps")
        texture.start(width, height, listener = ::deliver)
        texture.handler.post(::open)
    }

    /** Returns once no picture comes any more. A camera still opening is closed when it has. */
    fun stop() {
        texture.handler.runAndWait {
            isStopped = true
            if (!isOpening) close()
        }
    }

    private fun close() {
        device?.close()
        device = null
        surface?.release()
        surface = null
        softener.release()
        texture.dispose()
    }

    @SuppressLint("MissingPermission")
    private fun open() {
        if (isStopped) return
        attempts += 1
        isOpening = true
        try {
            manager.openCamera(cameraId, object : CameraDevice.StateCallback() {
                override fun onOpened(opened: CameraDevice) {
                    isOpening = false
                    device = opened
                    if (isStopped) return close()
                    try {
                        configure(opened)
                    } catch (error: Exception) {
                        Log.e(TAG, "Camera session failed", error)
                    }
                }

                override fun onDisconnected(closed: CameraDevice) {
                    Log.w(TAG, "Camera taken by another app")
                    closed.close()
                    ended(closed)
                }

                override fun onError(failed: CameraDevice, code: Int) {
                    failed.close()
                    ended(failed)
                    retry("error $code", null)
                }
            }, texture.handler)
        } catch (error: Exception) {
            retry("cannot open", error)
        }
    }

    private fun ended(camera: CameraDevice) {
        if (device === camera) device = null
        if (isOpening && isStopped) close()
        isOpening = false
    }

    /** A camera the last call or another app is still closing opens a moment later. */
    private fun retry(reason: String, error: Exception?) {
        isOpening = false
        if (isStopped) return
        Log.w(TAG, "Camera attempt $attempts: $reason", error)
        if (attempts < 3) texture.handler.postDelayed(::open, 500)
    }

    @Suppress("DEPRECATION")
    private fun configure(camera: CameraDevice) {
        val target = Surface(texture.surfaceTexture)
        surface = target
        camera.createCaptureSession(listOf(target), object : CameraCaptureSession.StateCallback() {
            override fun onConfigured(session: CameraCaptureSession) {
                if (isStopped || device !== camera) return
                try {
                    session.setRepeatingRequest(request(camera, target), null, texture.handler)
                } catch (error: Exception) {
                    Log.e(TAG, "Camera capture failed", error)
                }
            }

            override fun onConfigureFailed(session: CameraCaptureSession) {
                Log.e(TAG, "Camera session was refused")
            }
        }, texture.handler)
    }

    private fun request(camera: CameraDevice, target: Surface): CaptureRequest {
        val builder = camera.createCaptureRequest(CameraDevice.TEMPLATE_RECORD)
        // A fixed range keeps 30 pictures a second in low light, where a wider one drops to 15.
        val rate = AndroidRTCViewSupport.LOCAL_CAMERA_CAPTURE_FPS
        characteristics.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)
            ?.minWithOrNull(compareBy<Range<Int>>({ kotlin.math.abs(it.upper - rate) }, { -it.lower }))
            ?.let { builder.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, it) }
        builder.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_ON)
        builder.set(CaptureRequest.CONTROL_AE_LOCK, false)
        AndroidRTCViewSupport.applyCamera2Stabilization(builder, characteristics)
        AndroidRTCViewSupport.applyCamera2Focus(builder, characteristics)
        builder.addTarget(target)
        return builder.build()
    }

    private fun deliver(captured: VideoFrame) {
        // Android turns and mirrors the texture for a phone held upright. Taken back, the
        // picture is as the sensor sees it, and its rotation says how the phone is held.
        val picture = (captured.buffer as VideoFrame.TextureBuffer).transformed(RendererCommon.aboutCentre {
            if (isFrontFacing) it.preScale(-1f, 1f)
            it.preRotate(-sensorOrientation.toFloat())
        })
        val held = when (displays.getDisplay(Display.DEFAULT_DISPLAY)?.rotation) {
            Surface.ROTATION_90 -> 90
            Surface.ROTATION_180 -> 180
            Surface.ROTATION_270 -> 270
            else -> 0
        }
        val rotation = (sensorOrientation + (if (isFrontFacing) held else 360 - held)) % 360
        val frame = VideoFrame(picture, rotation, captured.timestampNs)
        try {
            AndroidRTCViewSupport.deliverLocalPreviewCaptureFrame(frame)
            val isSoftened = AndroidCaptureUIPreferenceCache.isVideoAppearanceSofteningEnabled()
            send((if (isSoftened) softener.soften(picture) else null) ?: picture, rotation, texture.reader, source)
        } finally {
            frame.release()
        }
    }

    private companion object {
        const val TAG = "AndroidCameraCapture"
    }
}

/** The screen, sent to [source] at most [framesPerSecond] times a second and only when it changes. */
internal class AndroidScreenCapture(
    context: Context,
    shared: EglBase,
    consent: Intent,
    private var width: Int,
    private var height: Int,
    private val framesPerSecond: Int,
    private val source: Long,
    private val onStopped: () -> Unit,
) {
    private val texture = CaptureTexture.create("ScreenCapture", shared.eglBaseContext)
        ?: throw IllegalStateException("No GL context for the screen")
    private val projection: MediaProjection
    private var surface: Surface? = null
    private var display: VirtualDisplay? = null

    private val callback = object : MediaProjection.Callback() {
        override fun onStop() {
            Log.i(TAG, "MediaProjection stopped by system")
            onStopped()
        }

        /**
         * The phone was turned: the picture takes the screen's new shape, or the screen would be
         * sent as a band inside the old one. Android 14 and later call this.
         */
        override fun onCapturedContentResize(newWidth: Int, newHeight: Int) {
            if (newWidth == newHeight || width == height || (newWidth > newHeight) == (width > height)) return
            val turned = width
            width = height
            height = turned
            texture.start(width, height, interval, ::deliver)
            display?.resize(width, height, 400)
        }
    }
    private val interval = 1000L / maxOf(framesPerSecond, 1)

    private fun deliver(picture: VideoFrame) = send(picture.buffer as VideoFrame.TextureBuffer, 0, texture.reader, source)

    init {
        try {
            val manager = context.getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
            projection = manager.getMediaProjection(android.app.Activity.RESULT_OK, consent)
                ?: throw IllegalStateException("No MediaProjection for this consent")
        } catch (error: RuntimeException) {
            texture.dispose()
            throw error
        }
    }

    fun start() {
        projection.registerCallback(callback, texture.handler)
        texture.start(width, height, interval, ::deliver)
        val surface = Surface(texture.surfaceTexture)
        this.surface = surface
        display = projection.createVirtualDisplay(
            "ScreenShare", width, height, 400,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_PUBLIC or DisplayManager.VIRTUAL_DISPLAY_FLAG_PRESENTATION, surface, null, null)
    }

    /** Returns once nothing is captured any more. [onStopped] is not called. */
    fun stop() {
        texture.stop()
        display?.release()
        projection.unregisterCallback(callback)
        projection.stop()
        surface?.release()
        texture.dispose()
    }

    private companion object {
        const val TAG = "AndroidScreenCapture"
    }
}

/** The microphone, 48 kHz mono in pieces of 20 ms. The app holds the RECORD_AUDIO permission. */
private class Microphone {
    @Volatile
    private var isOpen = true

    private val worker = thread(name = "Microphone") {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
        try {
            capture()
        } catch (error: RuntimeException) {
            Log.e(TAG, "The microphone failed", error)
        }
    }

    fun close() {
        isOpen = false
        worker.join()
    }

    @SuppressLint("MissingPermission")
    private fun capture() {
        val samples = RATE / 50
        val minimum = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val record = AudioRecord(
            MediaRecorder.AudioSource.VOICE_COMMUNICATION, RATE, AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT, maxOf(minimum, samples * 2 * 4))
        val echo = if (AcousticEchoCanceler.isAvailable()) AcousticEchoCanceler.create(record.audioSessionId) else null
        val noise = if (NoiseSuppressor.isAvailable()) NoiseSuppressor.create(record.audioSessionId) else null
        try {
            check(record.state == AudioRecord.STATE_INITIALIZED) { "the microphone could not be opened" }
            echo?.setEnabled(true)
            noise?.setEnabled(true)
            record.startRecording()
            val memory = ByteBuffer.allocateDirect(samples * 2).order(ByteOrder.nativeOrder())
            while (isOpen) {
                val read = record.read(memory, samples * 2)
                check(read >= 0) { "the microphone stopped: $read" }
                if (read > 0) AndroidMediaBridge.capturedSound(memory, read / 2, RATE, System.nanoTime())
            }
            record.stop()
        } finally {
            echo?.release()
            noise?.release()
            record.release()
        }
    }

    private companion object {
        const val TAG = "Microphone"
        const val RATE = 48_000
    }
}

/** One person's sound. Android mixes the players and picks the route. */
private class SpeakerPlayer {
    private var track: AudioTrack? = null
    private var sampleRate = 0
    private var channels = 0

    @Synchronized
    fun play(memory: ByteBuffer, sampleRate: Int, channels: Int) {
        if (track == null || this.sampleRate != sampleRate || this.channels != channels) {
            track?.release()
            this.sampleRate = sampleRate
            this.channels = channels
            val mask = if (channels == 2) AudioFormat.CHANNEL_OUT_STEREO else AudioFormat.CHANNEL_OUT_MONO
            val minimum = AudioTrack.getMinBufferSize(sampleRate, mask, AudioFormat.ENCODING_PCM_16BIT)
            track = AudioTrack.Builder()
                .setAudioAttributes(
                    AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
                .setAudioFormat(
                    AudioFormat.Builder().setSampleRate(sampleRate).setChannelMask(mask)
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                // A fifth of a second at most waits here; what comes faster is dropped.
                .setBufferSizeInBytes(maxOf(minimum, sampleRate / 5 * 2 * channels))
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build().also { it.play() }
        }
        track?.write(memory, memory.remaining(), AudioTrack.WRITE_NON_BLOCKING)
    }

    @Synchronized
    fun close() {
        track?.release()
        track = null
    }
}
