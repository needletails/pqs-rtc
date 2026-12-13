package pqsrtc.module

import android.content.res.Configuration
import android.content.pm.ApplicationInfo
import android.graphics.Matrix
import android.graphics.Outline
import android.graphics.PixelFormat
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CaptureRequest
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import android.view.ViewOutlineProvider
import kotlin.math.max
import kotlin.math.min
import skip.foundation.ProcessInfo
import java.nio.FloatBuffer
import java.util.ConcurrentModificationException
import java.util.WeakHashMap

/**
 * Holds the MediaProjection consent result entirely on the Kotlin side.
 *
 * The consent `Intent` is an arbitrary Java object that SkipBridge cannot bridge into native
 * Swift (`Fatal error: Unable to bridge Kotlin/Java instance`). The app's consent launcher
 * stores it here, only the bridge-safe `resultCode` crosses into Swift, and the screen
 * capturer consumes the intent directly from this holder when it starts.
 */
object AndroidMediaProjectionResultHolder {
    private var resultCode: Int = 0
    private var intent: android.content.Intent? = null

    @Synchronized
    fun store(code: Int, data: android.content.Intent) {
        resultCode = code
        intent = data
    }

    /** One-shot read: MediaProjection consent intents are single-use. */
    @Synchronized
    fun consume(): android.content.Intent? {
        val data = intent
        intent = null
        return data
    }

    @Synchronized
    fun hasResult(): Boolean = intent != null

    @Synchronized
    fun clear() {
        resultCode = 0
        intent = null
    }
}

/**
 * Cached call-UI prefs for capture/render hot paths. Avoids per-frame Swift/UserDefaults bridging
 * and keeps Compose update blocks from synchronously re-reading preferences on the main thread.
 */
object AndroidCaptureUIPreferenceCache {
    private const val KEY_SOFTENING = "PQSRTC.videoAppearanceSoftening"
    private const val KEY_MIRROR = "PQSRTC.localVideoMirrored"
    private const val MIN_REFRESH_MS = 250L

    @Volatile
    private var softeningEnabled: Boolean = true

    @Volatile
    private var localMirrored: Boolean = true

    @Volatile
    private var lastRefreshUptimeMs: Long = 0L

    @Volatile
    private var preferenceListenerRegistered = false

    fun invalidateAndRefresh() {
        lastRefreshUptimeMs = 0L
        refreshFromStoredPreferences()
    }

    fun refreshFromStoredPreferences() {
        val ctx = ProcessInfo.processInfo.androidContext
        val prefs = ctx.getSharedPreferences(
            "${ctx.packageName}_preferences",
            android.content.Context.MODE_PRIVATE,
        )
        ensurePreferenceChangeListener(prefs)
        softeningEnabled =
            if (!prefs.contains(KEY_SOFTENING)) {
                true
            } else {
                prefs.getBoolean(KEY_SOFTENING, true)
            }
        localMirrored =
            if (!prefs.contains(KEY_MIRROR)) {
                true
            } else {
                prefs.getBoolean(KEY_MIRROR, true)
            }
        lastRefreshUptimeMs = android.os.SystemClock.uptimeMillis()
    }

    private fun refreshIfStale() {
        val now = android.os.SystemClock.uptimeMillis()
        if (now - lastRefreshUptimeMs < MIN_REFRESH_MS) return
        refreshFromStoredPreferences()
    }

    fun isVideoAppearanceSofteningEnabled(): Boolean {
        refreshIfStale()
        return softeningEnabled
    }

    fun isLocalVideoMirroredEnabled(): Boolean {
        refreshIfStale()
        return localMirrored
    }

    private fun ensurePreferenceChangeListener(prefs: android.content.SharedPreferences) {
        if (preferenceListenerRegistered) return
        preferenceListenerRegistered = true
        prefs.registerOnSharedPreferenceChangeListener { _, key ->
            if (key == KEY_SOFTENING || key == KEY_MIRROR) {
                lastRefreshUptimeMs = 0L
                refreshFromStoredPreferences()
            }
        }
    }
}

/// Skin-weighted softening of the sent picture, drawn into a texture of its own. It lives on
/// the capture's GL thread, where its picture is also read.
internal class AppearanceSoftener {
    private var drawer: AppearanceSoftenGlDrawer? = null
    private var frameBuffer = 0
    private var texture = 0
    private var width = 0
    private var height = 0
    private var hasFailed = false

    /// The softened picture, good until the next call. Null when this GPU cannot do it: the
    /// picture then goes out as it is.
    fun soften(picture: VideoFrame.TextureBuffer): VideoFrame.TextureBuffer? {
        if (hasFailed) return null
        try {
            prepare(picture.width, picture.height)
            val drawer = drawer ?: AppearanceSoftenGlDrawer().also { drawer = it }
            val matrix = RendererCommon.convertMatrixFromAndroidGraphicsMatrix(picture.transform)
            GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, frameBuffer)
            drawer.drawOes(picture.textureId, matrix, width, height, 0, 0, width, height)
            GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, 0)
            GlUtil.checkNoGLES2Error("AppearanceSoftener.soften")
        } catch (error: RuntimeException) {
            hasFailed = true
            GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, 0)
            Log.w("AppearanceSoftener", "Softening failed; sending the camera's picture", error)
            return null
        }
        return VideoFrame.TextureBuffer(width, height, texture, false, Matrix()) {}
    }

    private fun prepare(width: Int, height: Int) {
        if (texture != 0 && this.width == width && this.height == height) return
        this.width = width
        this.height = height
        if (texture == 0) {
            texture = GlUtil.createTexture(GLES20.GL_TEXTURE_2D)
            val ids = IntArray(1)
            GLES20.glGenFramebuffers(1, ids, 0)
            frameBuffer = ids[0]
        }
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, texture)
        GLES20.glTexImage2D(
            GLES20.GL_TEXTURE_2D, 0, GLES20.GL_RGBA, width, height, 0, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, null)
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, 0)
        GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, frameBuffer)
        GLES20.glFramebufferTexture2D(
            GLES20.GL_FRAMEBUFFER, GLES20.GL_COLOR_ATTACHMENT0, GLES20.GL_TEXTURE_2D, texture, 0)
        GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, 0)
    }

    fun release() {
        drawer?.release()
        drawer = null
        if (texture == 0) return
        GLES20.glDeleteTextures(1, intArrayOf(texture), 0)
        GLES20.glDeleteFramebuffers(1, intArrayOf(frameBuffer), 0)
        texture = 0
        frameBuffer = 0
    }
}

/// Skin mix at the draw target resolution (overlay or send frame). Kernel and
/// blend match Apple `MetalProcessor` (`min(extent)/240`, 0.45) so this is
/// a chroma-masked touch-up, not a whole-frame blur (lesson 108).
private class AppearanceSoftenGlDrawer : RendererCommon.GlDrawer {
    private var oesShader: RoundedRectGlDrawer.ShaderProgram? = null
    private var rgbShader: RoundedRectGlDrawer.ShaderProgram? = null

    override fun drawOes(
        oesTextureId: Int,
        texMatrix: FloatArray,
        frameWidth: Int,
        frameHeight: Int,
        viewportX: Int,
        viewportY: Int,
        viewportWidth: Int,
        viewportHeight: Int,
    ) {
        val shader = oesShader ?: AppearanceSoftenShader.create(AppearanceSoftenShader.Kind.OES).also { oesShader = it }
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, oesTextureId)
        AppearanceSoftenShader.draw(shader, texMatrix, viewportX, viewportY, viewportWidth, viewportHeight, 1f)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, 0)
    }

    override fun drawRgb(
        textureId: Int,
        texMatrix: FloatArray,
        frameWidth: Int,
        frameHeight: Int,
        viewportX: Int,
        viewportY: Int,
        viewportWidth: Int,
        viewportHeight: Int,
    ) {
        val shader = rgbShader ?: AppearanceSoftenShader.create(AppearanceSoftenShader.Kind.RGB).also { rgbShader = it }
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, textureId)
        AppearanceSoftenShader.draw(shader, texMatrix, viewportX, viewportY, viewportWidth, viewportHeight, 1f)
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, 0)
    }

    override fun drawYuv(
        yuvTextures: IntArray,
        texMatrix: FloatArray,
        frameWidth: Int,
        frameHeight: Int,
        viewportX: Int,
        viewportY: Int,
        viewportWidth: Int,
        viewportHeight: Int,
    ) {
    }

    override fun release() {
        oesShader?.release()
        rgbShader?.release()
        oesShader = null
        rgbShader = null
    }
}

private object AppearanceSoftenShader {
    enum class Kind { OES, RGB, YUV }

    fun create(kind: Kind): RoundedRectGlDrawer.ShaderProgram {
        // Keep rounded=true so uRadiusPx / uViewportOrigin stay live. Drivers
        // strip unused uniforms; GlShader.getUniformLocation then throws
        // and the send path retried compile+log every frame (Device3 10:28).
        val shader = GlShader(VERTEX, fragmentSource(kind, rounded = true))
        shader.useProgram()
        GLES20.glUniform1i(shader.getUniformLocation("tex"), 0)
        return RoundedRectGlDrawer.ShaderProgram(
            shader = shader,
            texMatLoc = shader.getUniformLocation("tex_mat"),
            radiusLoc = shader.getUniformLocation("uRadiusPx"),
            softenLoc = shader.getUniformLocation("uSoften"),
            originLoc = shader.getUniformLocation("uViewportOrigin"),
            sizeLoc = shader.getUniformLocation("uViewportSize"),
        )
    }

    fun draw(
        shader: RoundedRectGlDrawer.ShaderProgram,
        texMatrix: FloatArray,
        viewportX: Int,
        viewportY: Int,
        viewportWidth: Int,
        viewportHeight: Int,
        soften: Float,
    ) {
        GLES20.glDisable(GLES20.GL_BLEND)
        GLES20.glViewport(viewportX, viewportY, viewportWidth, viewportHeight)
        shader.shader.useProgram()
        GLES20.glUniformMatrix4fv(shader.texMatLoc, 1, false, texMatrix, 0)
        GLES20.glUniform1f(shader.radiusLoc, 0f)
        GLES20.glUniform1f(shader.softenLoc, if (soften > 0.5f) 1f else 0f)
        GLES20.glUniform2f(shader.originLoc, viewportX.toFloat(), viewportY.toFloat())
        GLES20.glUniform2f(shader.sizeLoc, viewportWidth.toFloat(), viewportHeight.toFloat())
        shader.shader.setVertexAttribArray("in_pos", 2, NDC)
        shader.shader.setVertexAttribArray("in_tc", 2, TEX)
        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        GlUtil.checkNoGLES2Error("AppearanceSoftenShader.draw")
    }

    const val VERTEX =
        "varying vec2 tc;\n" +
            "attribute vec4 in_pos;\n" +
            "attribute vec4 in_tc;\n" +
            "uniform mat4 tex_mat;\n" +
            "void main() {\n" +
            "  gl_Position = in_pos;\n" +
            "  tc = (tex_mat * in_tc).xy;\n" +
            "}\n"

    const val APPEARANCE =
        "vec4 appearanceColor() {\n" +
            "  vec4 color = sampleColor(tc);\n" +
            "  if (uSoften <= 0.5) return color;\n" +
            "  float px = max(1.5, min(uViewportSize.x, uViewportSize.y) / 240.0);\n" +
            "  vec2 o = vec2(px) / max(uViewportSize, vec2(1.0));\n" +
            "  vec4 blur = (color\n" +
            "    + sampleColor(tc + vec2(o.x, 0.0))\n" +
            "    + sampleColor(tc - vec2(o.x, 0.0))\n" +
            "    + sampleColor(tc + vec2(0.0, o.y))\n" +
            "    + sampleColor(tc - vec2(0.0, o.y))\n" +
            "    + sampleColor(tc + vec2(o.x, o.y))\n" +
            "    + sampleColor(tc - vec2(o.x, o.y))\n" +
            "    + sampleColor(tc + vec2(o.x, -o.y))\n" +
            "    + sampleColor(tc + vec2(-o.x, o.y))) * 0.111111;\n" +
            "  float R = color.r * 255.0;\n" +
            "  float G = color.g * 255.0;\n" +
            "  float B = color.b * 255.0;\n" +
            "  float Y = 0.299 * R + 0.587 * G + 0.114 * B;\n" +
            "  float Cb = 128.0 - 0.168736 * R - 0.331264 * G + 0.5 * B;\n" +
            "  float Cr = 128.0 + 0.5 * R - 0.418688 * G - 0.081312 * B;\n" +
            "  float dcb = abs(Cb - 102.0) / 25.0;\n" +
            "  float dcr = abs(Cr - 153.0) / 20.0;\n" +
            "  float dist = dcb * dcb + dcr * dcr;\n" +
            "  float skin = dist >= 1.6 ? 0.0 : (dist <= 0.7 ? 1.0 : (1.6 - dist) / 0.9);\n" +
            "  if (Y < 40.0 || Y > 250.0) skin = 0.0;\n" +
            "  return vec4(mix(color.rgb, blur.rgb, 0.45 * skin * uSoften), color.a);\n" +
            "}\n"

    private val NDC: FloatBuffer = GlUtil.createFloatBuffer(
        floatArrayOf(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f)
    )
    private val TEX: FloatBuffer = GlUtil.createFloatBuffer(
        floatArrayOf(0f, 0f, 1f, 0f, 0f, 1f, 1f, 1f)
    )

    fun fragmentSource(kind: Kind, rounded: Boolean): String {
        val header = when (kind) {
            Kind.OES ->
                "#extension GL_OES_EGL_image_external : require\n" +
                    "precision mediump float;\n" +
                    "varying vec2 tc;\n" +
                    "uniform samplerExternalOES tex;\n"
            Kind.RGB ->
                "precision mediump float;\n" +
                    "varying vec2 tc;\n" +
                    "uniform sampler2D tex;\n"
            Kind.YUV ->
                "precision mediump float;\n" +
                    "varying vec2 tc;\n" +
                    "uniform sampler2D y_tex;\n" +
                    "uniform sampler2D u_tex;\n" +
                    "uniform sampler2D v_tex;\n"
        }
        val sample = when (kind) {
            Kind.OES, Kind.RGB ->
                "vec4 sampleColor(vec2 uv) { return texture2D(tex, uv); }\n"
            Kind.YUV ->
                "vec4 sampleColor(vec2 uv) {\n" +
                    "  float y = texture2D(y_tex, uv).r * 1.16438;\n" +
                    "  float u = texture2D(u_tex, uv).r;\n" +
                    "  float v = texture2D(v_tex, uv).r;\n" +
                    "  return vec4(y + 1.59603 * v - 0.874202,\n" +
                    "    y - 0.391762 * u - 0.812968 * v + 0.531668,\n" +
                    "    y + 2.01723 * u - 1.08563, 1.0);\n" +
                    "}\n"
        }
        val uniforms =
            "uniform float uRadiusPx;\n" +
                "uniform float uSoften;\n" +
                "uniform vec2 uViewportOrigin;\n" +
                "uniform vec2 uViewportSize;\n"
        val roundedAlpha =
            "float roundedAlpha() {\n" +
                "  if (uRadiusPx <= 0.5) return 1.0;\n" +
                "  vec2 p = gl_FragCoord.xy - uViewportOrigin;\n" +
                "  vec2 halfSize = uViewportSize * 0.5;\n" +
                "  vec2 q = abs(p - halfSize) - halfSize + vec2(uRadiusPx);\n" +
                "  float dist = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - uRadiusPx;\n" +
                "  return 1.0 - smoothstep(-0.75, 0.75, dist);\n" +
                "}\n"
        val main = if (rounded) {
            "void main() {\n" +
                "  vec4 color = appearanceColor();\n" +
                "  gl_FragColor = vec4(color.rgb, color.a * roundedAlpha());\n" +
                "}\n"
        } else {
            "void main() {\n" +
                "  gl_FragColor = appearanceColor();\n" +
                "}\n"
        }
        return header + uniforms + (if (rounded) roundedAlpha else "") + sample + APPEARANCE + main
    }
}

internal object AndroidRemoteVideoTrackAttachPolicy {
    fun tracksShareRendererSinkSource(lhs: AndroidVideoTrack, rhs: AndroidVideoTrack): Boolean = lhs === rhs
}

internal object AndroidRendererLayoutPolicy {
    fun shouldSkipConferenceTileComposeUpdate(
        hostWidth: Int,
        hostHeight: Int,
        layoutLock: Int,
        lastHostWidth: Int,
        lastHostHeight: Int,
        lastLayoutLock: Int,
        rendererEglNeedsSurfaceResync: Boolean,
        conferenceRendererFillsHost: Boolean = false,
    ): Boolean {
        if (conferenceRendererFillsHost) return false
        if (hostWidth <= 0 || hostHeight <= 0) return false
        if (rendererEglNeedsSurfaceResync) return false
        return hostWidth == lastHostWidth
            && hostHeight == lastHostHeight
            && layoutLock == lastLayoutLock
    }

    fun shouldReconcileAfterLayoutChange(
        previousWidth: Int,
        previousHeight: Int,
        newWidth: Int,
        newHeight: Int,
        hasPendingTrack: Boolean,
        rendererHasSink: Boolean,
        hasAttachedTrack: Boolean,
    ): Boolean {
        if (newWidth <= 0 || newHeight <= 0) return false
        val dimensionsChanged = previousWidth != newWidth || previousHeight != newHeight
        if (dimensionsChanged) return true
        if (!hasPendingTrack && rendererHasSink) return false
        if (!hasPendingTrack && !hasAttachedTrack) return false
        if (hasPendingTrack || !rendererHasSink) return true
        return false
    }

    fun isLikelyTransientRotationSurfaceMeasure(
        previousWidth: Int,
        previousHeight: Int,
        newWidth: Int,
        newHeight: Int,
    ): Boolean {
        return previousWidth > 0
            && previousHeight > 0
            && newWidth > 0
            && newHeight > 0
            && previousWidth != newWidth
            && previousHeight != newHeight
    }

    fun isLikelyFullscreenHost(
        hostWidth: Int,
        hostHeight: Int,
        windowWidth: Int,
        windowHeight: Int,
    ): Boolean {
        if (hostWidth <= 0 || hostHeight <= 0 || windowWidth <= 0 || windowHeight <= 0) {
            return false
        }
        return hostWidth * 10 >= windowWidth * 9 && hostHeight * 10 >= windowHeight * 9
    }

    fun isLikelyUnsettledFragmentHost(
        hostWidth: Int,
        hostHeight: Int,
        windowWidth: Int,
        windowHeight: Int,
    ): Boolean {
        if (hostWidth <= 0 || hostHeight <= 0 || windowWidth <= 0 || windowHeight <= 0) {
            return true
        }
        // Device3 16:9 leftover (1002×564) is ~21% of 1080×2520 — not a
        // rotation fragment. Treating it as one MATCH_PARENT-FILLed the tile.
        if (isLikelySettledSixteenByNineCell(hostWidth, hostHeight)) {
            return false
        }
        return hostWidth * hostHeight * 8 < windowWidth * windowHeight
    }

    /// Compose conference cells are `aspectRatio(16/9)` (Device3 leftover
    /// 1002×564). A phone fullscreen pane is never this (1080×2520 ≈ 9:21).
    fun isLikelySettledSixteenByNineCell(
        hostWidth: Int,
        hostHeight: Int,
    ): Boolean {
        if (hostWidth <= 0 || hostHeight <= 0) return false
        val widthByNine = hostWidth * 9
        val heightBySixteen = hostHeight * 16
        val delta = kotlin.math.abs(widthByNine - heightBySixteen)
        return delta * 10 <= maxOf(widthByNine, heightBySixteen)
    }

    /// Portrait 16:9 row tracks the short window side (Device3 1002 vs 1080).
    /// Landscape 16:9 row tracks the short window height (Device3 644 vs 1080).
    /// Portrait leftover 564/1080 must not count as the landscape cell
    /// (Device3 23:05:32: 317×564 wrap while chrome was already 2394×231).
    fun conferenceCellMatchesWindow(
        cellWidth: Int,
        cellHeight: Int,
        windowWidth: Int,
        windowHeight: Int,
    ): Boolean {
        if (cellWidth <= 0 || cellHeight <= 0 || windowWidth <= 0 || windowHeight <= 0) {
            return false
        }
        if (!isLikelySettledSixteenByNineCell(cellWidth, cellHeight)) return false
        return if (windowHeight > windowWidth) {
            cellWidth <= windowWidth && cellWidth * 5 >= windowWidth * 4
        } else {
            cellHeight <= windowHeight && cellHeight * 20 >= windowHeight * 11
        }
    }

    /// A 0×0 remount must not guess display metrics. OnLayout applies scale.
    fun shouldApplyRemoteCameraScale(hostWidth: Int, hostHeight: Int): Boolean {
        return hostWidth > 0 && hostHeight > 0
    }

    @Suppress("UNUSED_PARAMETER")
    fun shouldDeferAspectFitWrapContent(
        preferFit: Boolean,
        forceFit: Boolean = false,
        windowOrientationMatchesConfiguration: Boolean,
        hostWidth: Int,
        hostHeight: Int,
        windowWidth: Int,
        windowHeight: Int,
        previousHostWidth: Int,
        previousHostHeight: Int,
    ): Boolean {
        // Dual-axis 1-up → 16:9 (1080×2520 → 1002×564) is a settled conference
        // tile, not a rotation fragment. Letterbox in this apply; previous size
        // is unused once fullscreen leftover and fragment hosts are filtered.
        // True 1:1 (`forceFit == false`) letterboxes a mismatched remote on the
        // fullscreen pane instead of SCALE_ASPECT_FILL-cropping landscape.
        if (!preferFit) return false
        // 16:9 conference cell. Do not MATCH_PARENT-FILL while waiting for
        // a “settled window” — Device3 14:39 leftover stayed 1002×564.
        if (forceFit && isLikelySettledSixteenByNineCell(hostWidth, hostHeight)) {
            if (windowWidth <= 0 || windowHeight <= 0) return false
            if (conferenceCellMatchesWindow(
                    hostWidth,
                    hostHeight,
                    windowWidth,
                    windowHeight,
                )
            ) {
                return false
            }
            return true
        }
        if (!windowOrientationMatchesConfiguration) return true
        if (hostWidth <= 0 || hostHeight <= 0) return true
        if (isLikelyFullscreenHost(hostWidth, hostHeight, windowWidth, windowHeight)) {
            return forceFit
        }
        if (isLikelyUnsettledFragmentHost(hostWidth, hostHeight, windowWidth, windowHeight)) {
            return true
        }
        // applySolo while Compose is still the 16:9 cell (Device3 22:45:36:
        // leftover letterboxed to 317×564 and never left that size).
        return shouldDeferSoloExactLetterboxOnNonFullscreenHost(
            forceFit = forceFit,
            hostIsFullscreen = false,
        )
    }

    /// 2→1 `applySolo` runs before Compose `fillMaxSize`. Exact letterbox
    /// against the leftover 16:9 cell is 317×564, not 1:1.
    fun shouldDeferSoloExactLetterboxOnNonFullscreenHost(
        forceFit: Boolean,
        hostIsFullscreen: Boolean,
    ): Boolean {
        return !forceFit && !hostIsFullscreen
    }

    /// Conference lock on a still-fullscreen leftover must drop the 1:1 exact
    /// letterbox (Device3 22:16: 1080×607 overflowed the 16:9 cell).
    fun shouldResetMatchParentWhenDeferringConferenceLetterbox(): Boolean {
        return true
    }

    /// `reinitializeRendererSurfaceForLayoutChange` at 0×0 tears EGL on main
    /// and cannot create a holder (Device3 22:43:57 nudge).
    fun shouldAllowEglReinitWhileSurfaceNotReady(): Boolean {
        return false
    }

    /// Re-calling attach while already queued and the surface is still 0×0
    /// storms main (Device3 22:16:45–22:18:25).
    fun shouldSkipRedundantAttachWhileSurfaceNotReady(
        surfaceReady: Boolean,
        alreadyQueuedSameLiveTrack: Boolean,
    ): Boolean {
        return !surfaceReady && alreadyQueuedSameLiveTrack
    }

    fun letterboxExactSize(
        frameWidth: Int,
        frameHeight: Int,
        frameRotation: Int,
        hostWidth: Int,
        hostHeight: Int,
    ): Pair<Int, Int> {
        if (frameWidth <= 0 || frameHeight <= 0 || hostWidth <= 0 || hostHeight <= 0) {
            return Pair(0, 0)
        }
        var rotation = frameRotation % 360
        if (rotation < 0) rotation += 360
        val uprightWidth = if (rotation == 90 || rotation == 270) frameHeight else frameWidth
        val uprightHeight = if (rotation == 90 || rotation == 270) frameWidth else frameHeight
        return if (uprightWidth * hostHeight > uprightHeight * hostWidth) {
            val fittedHeight = maxOf(1, hostWidth * uprightHeight / uprightWidth)
            Pair(hostWidth, minOf(hostHeight, fittedHeight))
        } else {
            val fittedWidth = maxOf(1, hostHeight * uprightWidth / uprightHeight)
            Pair(minOf(hostWidth, fittedWidth), hostHeight)
        }
    }

    /// Settled 16:9 conference cell (1002×564 on Device3). Not the leftover
    /// fullscreen pane and not a rotation fragment. Letterbox in this apply —
    /// do not MATCH_PARENT-FILL and wait for a later 317 hop.
    fun shouldLetterboxSettledConferenceCell(
        forceFit: Boolean,
        hostWidth: Int,
        hostHeight: Int,
        windowWidth: Int,
        windowHeight: Int,
    ): Boolean {
        if (!forceFit) return false
        if (hostWidth <= 0 || hostHeight <= 0) return false
        // 16:9 cell even when a bad windowSize equals the tile (1002×564
        // looks fullscreen against itself → leftover FILL). Phone 1:1 is
        // never 16:9.
        if (isLikelySettledSixteenByNineCell(hostWidth, hostHeight)) {
            if (windowWidth <= 0 || windowHeight <= 0) return true
            return conferenceCellMatchesWindow(
                hostWidth,
                hostHeight,
                windowWidth,
                windowHeight,
            )
        }
        if (windowWidth <= 0 || windowHeight <= 0) return false
        if (isLikelyFullscreenHost(hostWidth, hostHeight, windowWidth, windowHeight)) {
            return false
        }
        if (isLikelyUnsettledFragmentHost(hostWidth, hostHeight, windowWidth, windowHeight)) {
            return false
        }
        return true
    }

    /// Same-size OnLayout skipped leftover letterbox after a MATCH_PARENT
    /// apply (Device3 14:41:58: 317 then 1002, stuck FILL).
    @Suppress("UNUSED_PARAMETER")
    fun shouldReapplyConferenceLetterboxOnSameSizeLayout(
        forceFit: Boolean,
        hostWidth: Int,
        hostHeight: Int,
        rendererUsesMatchParent: Boolean,
        rendererFillsHost: Boolean = false,
        windowWidth: Int = 0,
        windowHeight: Int = 0,
    ): Boolean {
        if (!isLikelySettledSixteenByNineCell(hostWidth, hostHeight)) return false
        if (windowWidth > 0 && windowHeight > 0
            && !conferenceCellMatchesWindow(
                hostWidth,
                hostHeight,
                windowWidth,
                windowHeight,
            )
        ) {
            return false
        }
        return rendererUsesMatchParent || rendererFillsHost
    }

    /// Unknown inbound frame still letterboxes a portrait camera in the 16:9
    /// cell (Device3 10:55: 1002×564 FILL until 180×320 arrived → 317×564).
    fun letterboxExactSizeOrPortraitFallback(
        frameWidth: Int,
        frameHeight: Int,
        frameRotation: Int,
        hostWidth: Int,
        hostHeight: Int,
    ): Pair<Int, Int> {
        val exact = letterboxExactSize(
            frameWidth,
            frameHeight,
            frameRotation,
            hostWidth,
            hostHeight,
        )
        if (exact.first > 0 && exact.second > 0) return exact
        return letterboxExactSize(9, 16, 0, hostWidth, hostHeight)
    }

    /// Leftover surface hop `1080×2520 → 1002×564` is the 16:9 cell. That
    /// dual-axis change is `surface_holder_rotation_skip` (no EGL reinit) and
    /// never letterboxed — leftover stayed MATCH_PARENT-FILL (Device3 17:49:34).
    /// Rejoin leftover can still be SOLO-locked from 1-up when this hop
    /// arrives (Device3 19:19:56: first 1→2 `1002 → 317`, rejoin stayed
    /// `1002` FILL). 1-up fullscreen is never 16:9 (`1080×2520`).
    /// Rejoin leftover can report 1002×564 with wrap-content params (parent
    /// EXACT-measured the cell). Requiring MATCH_PARENT skipped letterbox
    /// (Device3 22:11:15: leftover `1080 → 1002` FILL; new tile already 317).
    @Suppress("UNUSED_PARAMETER")
    fun shouldLetterboxConferenceSurface(
        forceFit: Boolean,
        soloLocked: Boolean,
        surfaceWidth: Int,
        surfaceHeight: Int,
        rendererUsesMatchParent: Boolean,
        windowWidth: Int = 0,
        windowHeight: Int = 0,
    ): Boolean {
        if (!isLikelySettledSixteenByNineCell(surfaceWidth, surfaceHeight)) {
            return false
        }
        if (windowWidth <= 0 || windowHeight <= 0) return true
        return conferenceCellMatchesWindow(
            surfaceWidth,
            surfaceHeight,
            windowWidth,
            windowHeight,
        )
    }

    /// `applyConference` often runs while leftover host is still 1:1. Use the
    /// last settled 16:9 cell from the previous 2-up (Device3 22:11:15 rejoin).
    /// Do not reuse a portrait cell after the window is landscape (Device3
    /// 23:05:32: remembered 1002×564 → 317 wrap while chrome was 2394×231).
    fun shouldUseRememberedSettledConferenceTile(
        hostWidth: Int,
        hostHeight: Int,
        rememberedWidth: Int,
        rememberedHeight: Int,
        windowWidth: Int = 0,
        windowHeight: Int = 0,
    ): Boolean {
        if (!isLikelySettledSixteenByNineCell(rememberedWidth, rememberedHeight)) {
            return false
        }
        if (isLikelySettledSixteenByNineCell(hostWidth, hostHeight)) return false
        if (windowWidth > 0 && windowHeight > 0
            && !conferenceCellMatchesWindow(
                rememberedWidth,
                rememberedHeight,
                windowWidth,
                windowHeight,
            )
        ) {
            return false
        }
        return true
    }

    /// Apply left the leftover FILLING the 16:9 cell. Force the exact wrap.
    fun shouldForceConferenceLetterboxExactSize(
        rendererUsesMatchParent: Boolean,
        rendererWidth: Int,
        rendererHeight: Int,
        tileWidth: Int,
        tileHeight: Int,
        windowWidth: Int = 0,
        windowHeight: Int = 0,
    ): Boolean {
        if (!isLikelySettledSixteenByNineCell(tileWidth, tileHeight)) return false
        if (windowWidth > 0 && windowHeight > 0
            && !conferenceCellMatchesWindow(
                tileWidth,
                tileHeight,
                windowWidth,
                windowHeight,
            )
        ) {
            return false
        }
        if (rendererUsesMatchParent) return true
        return rendererWidth == tileWidth && rendererHeight == tileHeight
    }

    /// Remount / MATCH_PARENT-FILL can leave `lastApplied` at 317×564 while
    /// the SurfaceView is MATCH_PARENT again (Device3 19:19:56 rejoin leftover).
    fun shouldSkipUnchangedConferenceLetterboxApply(
        lastPreferFit: Boolean?,
        lastDeferredFill: Boolean,
        lastLocalWidth: Int,
        lastLocalHeight: Int,
        lastExactWidth: Int,
        lastExactHeight: Int,
        preferFit: Boolean,
        localWidth: Int,
        localHeight: Int,
        exactWidth: Int,
        exactHeight: Int,
        rendererParentIsContainer: Boolean,
        rendererUsesMatchParent: Boolean,
    ): Boolean {
        if (!rendererParentIsContainer) return false
        if (lastPreferFit != preferFit) return false
        if (lastDeferredFill) return false
        if (lastLocalWidth != localWidth || lastLocalHeight != localHeight) return false
        if (lastExactWidth != exactWidth || lastExactHeight != exactHeight) return false
        if (exactWidth > 0 && exactHeight > 0 && rendererUsesMatchParent) return false
        return true
    }

    /// Compose `onSizeChanged` reports the 16:9 cell (1002×564). Native
    /// `container.width` can still be the leftover 1:1 pane (1080×2520) so
    /// apply MATCH_PARENT-FILLs (Device3 15:25:18).
    fun shouldApplyConferenceLetterboxForComposeTile(
        tileWidth: Int,
        tileHeight: Int,
        windowWidth: Int = 0,
        windowHeight: Int = 0,
    ): Boolean {
        if (!isLikelySettledSixteenByNineCell(tileWidth, tileHeight)) return false
        if (windowWidth <= 0 || windowHeight <= 0) return true
        return conferenceCellMatchesWindow(
            tileWidth,
            tileHeight,
            windowWidth,
            windowHeight,
        )
    }

    /// Portrait camera buffers often arrive as 180×320 rot=90. Swapping to
    /// “upright” landscape FILLs the 16:9 cell (~1002×563). Keep the buffer
    /// portrait so leftover matches the new tile (Device3 15:25:26 mm26
    /// 180×320 rot=0 → 317×564; leftover stayed 1002).
    fun conferenceLetterboxFrameRotation(
        frameWidth: Int,
        frameHeight: Int,
        frameRotation: Int,
    ): Int {
        if (frameWidth <= 0 || frameHeight <= 0) return 0
        if (frameHeight <= frameWidth) return frameRotation
        var rotation = frameRotation % 360
        if (rotation < 0) rotation += 360
        return if (rotation == 90 || rotation == 270) 0 else frameRotation
    }

    fun letterboxFillsSettledSixteenByNineCell(
        exactWidth: Int,
        exactHeight: Int,
        hostWidth: Int,
        hostHeight: Int,
    ): Boolean {
        if (!isLikelySettledSixteenByNineCell(hostWidth, hostHeight)) return false
        if (exactWidth <= 0 || exactHeight <= 0) return true
        return exactWidth * 20 >= hostWidth * 19 && exactHeight * 20 >= hostHeight * 19
    }

    /// Leftover already letterboxed in the 16:9 cell (317×564). A later apply
    /// that still reads leftover 1:1 `container.width` (1080×2520) must not
    /// MATCH_PARENT-FILL (Device3 16:46:48: 317 then 1002; BLAST 16:49:07).
    fun shouldKeepExistingConferenceLetterbox(
        forceFit: Boolean,
        hostWidth: Int,
        hostHeight: Int,
        lastExactWidth: Int,
        lastExactHeight: Int,
        lastLocalWidth: Int,
        lastLocalHeight: Int,
        rendererUsesMatchParent: Boolean,
        windowWidth: Int = 0,
        windowHeight: Int = 0,
        windowOrientationMatchesConfiguration: Boolean = true,
    ): Boolean {
        if (!forceFit) return false
        if (!windowOrientationMatchesConfiguration) return false
        if (rendererUsesMatchParent) return false
        if (lastExactWidth <= 0 || lastExactHeight <= 0) return false
        if (!isLikelySettledSixteenByNineCell(lastLocalWidth, lastLocalHeight)) return false
        if (letterboxFillsSettledSixteenByNineCell(
                lastExactWidth,
                lastExactHeight,
                lastLocalWidth,
                lastLocalHeight,
            )
        ) {
            return false
        }
        if (isLikelySettledSixteenByNineCell(hostWidth, hostHeight)) return false
        if (windowWidth > 0 && windowHeight > 0
            && !conferenceCellMatchesWindow(
                lastLocalWidth,
                lastLocalHeight,
                windowWidth,
                windowHeight,
            )
        ) {
            return false
        }
        if (lastExactWidth > hostWidth || lastExactHeight > hostHeight) {
            return false
        }
        return hostWidth > lastLocalWidth || hostHeight > lastLocalHeight
    }

    /// 16:9 conference cell: portrait cameras letterbox (317×564). A 16:9
    /// landscape frame may fill. A 9:16 buffer + 90° must not fill.
    fun letterboxExactSizeForSettledConferenceCell(
        frameWidth: Int,
        frameHeight: Int,
        frameRotation: Int,
        hostWidth: Int,
        hostHeight: Int,
    ): Pair<Int, Int> {
        val rotation = conferenceLetterboxFrameRotation(
            frameWidth,
            frameHeight,
            frameRotation,
        )
        val exact = letterboxExactSizeOrPortraitFallback(
            frameWidth,
            frameHeight,
            rotation,
            hostWidth,
            hostHeight,
        )
        val uprightIsSixteenByNine = if (frameWidth > 0 && frameHeight > 0) {
            val uprightWidth = if (rotation == 90 || rotation == 270) frameHeight else frameWidth
            val uprightHeight = if (rotation == 90 || rotation == 270) frameWidth else frameHeight
            isLikelySettledSixteenByNineCell(uprightWidth, uprightHeight)
        } else {
            false
        }
        if (letterboxFillsSettledSixteenByNineCell(
                exact.first,
                exact.second,
                hostWidth,
                hostHeight,
            ) && !uprightIsSixteenByNine
        ) {
            return letterboxExactSize(9, 16, 0, hostWidth, hostHeight)
        }
        return exact
    }

    fun isLikelyAspectFitWrapSurfaceMeasure(
        surfaceWidth: Int,
        surfaceHeight: Int,
        tileWidth: Int,
        tileHeight: Int,
    ): Boolean {
        if (surfaceWidth <= 0 || surfaceHeight <= 0 || tileWidth <= 0 || tileHeight <= 0) {
            return false
        }
        if (surfaceWidth == tileWidth && surfaceHeight == tileHeight) return false
        if (surfaceWidth > tileWidth || surfaceHeight > tileHeight) return false
        return (surfaceWidth == tileWidth && surfaceHeight < tileHeight)
            || (surfaceHeight == tileHeight && surfaceWidth < tileWidth)
    }

    @Suppress("UNUSED_PARAMETER")
    fun shouldReinitRendererEglForImmediateHolderResize(
        previousWidth: Int,
        previousHeight: Int,
        newWidth: Int,
        newHeight: Int,
        windowOrientationMatchesConfiguration: Boolean = false,
        tileWidth: Int = 0,
        tileHeight: Int = 0,
    ): Boolean {
        if (newWidth <= 0 || newHeight <= 0) return false
        if (previousWidth <= 0 || previousHeight <= 0) return false
        if (previousWidth == newWidth && previousHeight == newHeight) return false
        if (isLikelyTransientRotationSurfaceMeasure(
                previousWidth,
                previousHeight,
                newWidth,
                newHeight,
            )
        ) {
            return false
        }
        if (isLikelyAspectFitWrapSurfaceMeasure(
                newWidth,
                newHeight,
                tileWidth,
                tileHeight,
            )
        ) {
            return false
        }
        if (tileWidth > 0 && tileHeight > 0 &&
            (newWidth != tileWidth || newHeight != tileHeight)
        ) {
            return false
        }
        return true
    }

    fun shouldReinitRendererEglAfterComposeLayoutSettled(
        viewWidth: Int,
        viewHeight: Int,
        lastRendererWidth: Int,
        lastRendererHeight: Int,
        eglNeedsResync: Boolean,
        windowOrientationMatchesConfiguration: Boolean,
    ): Boolean {
        if (!eglNeedsResync) return false
        if (viewWidth <= 0 || viewHeight <= 0) return false
        if (!windowOrientationMatchesConfiguration) return false
        return viewWidth == lastRendererWidth && viewHeight == lastRendererHeight
    }

    /// Attach / sink-reconcile must not undo `surface_holder_rotation_skip`.
    fun shouldAllowAttachDrivenEglReinit(
        previousWidth: Int,
        previousHeight: Int,
        newWidth: Int,
        newHeight: Int,
        eglNeedsResync: Boolean,
        windowOrientationMatchesConfiguration: Boolean,
        tileWidth: Int,
        tileHeight: Int,
        lastRendererWidth: Int,
        lastRendererHeight: Int,
    ): Boolean {
        if (!eglNeedsResync) return false
        if (isLikelyTransientRotationSurfaceMeasure(
                previousWidth,
                previousHeight,
                newWidth,
                newHeight,
            )
        ) {
            return false
        }
        if (isLikelyAspectFitWrapSurfaceMeasure(
                newWidth,
                newHeight,
                tileWidth,
                tileHeight,
            )
        ) {
            return false
        }
        if (tileWidth > 0 && tileHeight > 0 &&
            (newWidth != tileWidth || newHeight != tileHeight)
        ) {
            return false
        }
        return shouldReinitRendererEglAfterComposeLayoutSettled(
            viewWidth = newWidth,
            viewHeight = newHeight,
            lastRendererWidth = lastRendererWidth,
            lastRendererHeight = lastRendererHeight,
            eglNeedsResync = true,
            windowOrientationMatchesConfiguration = windowOrientationMatchesConfiguration,
        )
    }
}

class CustomSurfaceViewRenderer : SurfaceViewRenderer {
    private var extraRotation: Int = 0
    private var normalizeToUpright: Boolean = false
    var renderedFrameObserver: (() -> Unit)? = null

    constructor(context: android.content.Context?) : super(context)
    constructor(context: android.content.Context?, attrs: android.util.AttributeSet?) : super(context, attrs)

    fun setExtraRotation(degrees: Int) {
        extraRotation = ((degrees % 360) + 360) % 360
    }

    fun setNormalizeToUpright(normalize: Boolean) {
        normalizeToUpright = normalize
    }

    override fun onFrame(frame: VideoFrame) {
        renderedFrameObserver?.invoke()
        val rot = (frame.rotation + extraRotation) % 360
        if (rot == frame.rotation) {
            super.onFrame(frame)
            return
        }
        super.onFrame(VideoFrame(frame.buffer, rot, frame.timestampNs))
    }
}

object AndroidRTCViewSupport {
    const val LOCAL_CAMERA_CAPTURE_FPS = 30

    /// The context the shown pictures' textures come from.
    @Volatile
    private var sharedCaptureEglBase: EglBase? = null

    fun sharedCaptureEglBase(): EglBase? = sharedCaptureEglBase

    @Volatile
    private var cachedDebuggable: Boolean? = null

    /// Direct/release APKs are not `FLAG_DEBUGGABLE`. Debug/`Log.d` stays off there.
    fun verboseNativeLogsEnabled(): Boolean {
        cachedDebuggable?.let { return it }
        val ctx = ProcessInfo.processInfo.androidContext ?: return false
        val enabled = (ctx.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
        cachedDebuggable = enabled
        return enabled
    }

    fun logD(tag: String, message: String) {
        if (verboseNativeLogsEnabled()) {
            Log.d(tag, message)
        }
    }

    fun rendererLayoutDiagnosticsEnabled(): Boolean {
        return verboseNativeLogsEnabled()
    }

    private val rendererFirstFrameCallbacks = WeakHashMap<SurfaceViewRenderer, () -> Unit>()
    private val rendererFirstFrameHandlerGenerations = WeakHashMap<SurfaceViewRenderer, Int>()
    private val rendererFirstFrameHandlers = WeakHashMap<SurfaceViewRenderer, (Int) -> Unit>()

    fun applyCamera2Stabilization(
        builder: CaptureRequest.Builder,
        characteristics: CameraCharacteristics?,
    ) {
        val optical = characteristics?.get(
            CameraCharacteristics.LENS_INFO_AVAILABLE_OPTICAL_STABILIZATION
        )
        if (optical != null && optical.contains(CaptureRequest.LENS_OPTICAL_STABILIZATION_MODE_ON)) {
            builder.set(
                CaptureRequest.LENS_OPTICAL_STABILIZATION_MODE,
                CaptureRequest.LENS_OPTICAL_STABILIZATION_MODE_ON,
            )
            builder.set(
                CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE,
                CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE_OFF,
            )
            return
        }
        val video = characteristics?.get(
            CameraCharacteristics.CONTROL_AVAILABLE_VIDEO_STABILIZATION_MODES
        )
        if (video != null && video.contains(CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE_ON)) {
            builder.set(
                CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE,
                CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE_ON,
            )
            builder.set(
                CaptureRequest.LENS_OPTICAL_STABILIZATION_MODE,
                CaptureRequest.LENS_OPTICAL_STABILIZATION_MODE_OFF,
            )
        }
    }

    fun applyCamera2Focus(
        builder: CaptureRequest.Builder,
        characteristics: CameraCharacteristics?,
    ) {
        val modes = characteristics?.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES)
        if (modes != null && modes.contains(CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO)) {
            builder.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO)
        }
    }

    fun createSurfaceViewRenderer(
        normalizeToUpright: Boolean,
        extraRotation: Int = 0,
        logTag: String
    ): SurfaceViewRenderer {
        val renderer = CustomSurfaceViewRenderer(ProcessInfo.processInfo.androidContext)
        renderer.setNormalizeToUpright(normalizeToUpright)
        renderer.setExtraRotation(extraRotation)
        renderer.setId(android.view.View.generateViewId())
        AndroidRTCViewSupport.logD(logTag, "INITIALIZED")
        return renderer
    }

    fun releaseRenderer(renderer: SurfaceViewRenderer, logTag: String) {
        try {
            renderer.release()
        } catch (e: Exception) {
            Log.w(logTag, "Error releasing renderer (context may be destroyed): ${e.message}")
        }
    }

    /// Hides a view during call-chrome minimize without destroying its SurfaceView holder.
    /// `View.GONE` tears down surfaces; off-screen translation does not move SurfaceView layers.
    /// `INVISIBLE` keeps EGL sinks live while removing the layer from the screen.
    fun setViewHiddenForCallChromeMinimize(view: android.view.View, hidden: Boolean, logTag: String) {
        // Do not reset translationX/Y. Native call-chrome drag stores position on the
        // tile ancestor; visibility apply runs on every chrome sync and would snap drag back.
        if (hidden) {
            view.alpha = 0f
            view.visibility = android.view.View.INVISIBLE
        } else {
            view.alpha = 1f
            view.visibility = android.view.View.VISIBLE
        }
        AndroidRTCViewSupport.logD(
            logTag,
            "[CallChromeMinimize] setViewHiddenForCallChromeMinimize hidden=$hidden " +
                "visibility=${view.visibility} alpha=${view.alpha}"
        )
    }

    fun isSurfaceReady(renderer: SurfaceViewRenderer): Boolean {
        return try {
            val surface = renderer.holder?.surface
            surface != null && surface.isValid && renderer.width > 0 && renderer.height > 0
        } catch (_: Exception) {
            false
        }
    }

    fun currentSurfaceDimensions(renderer: SurfaceViewRenderer): Pair<Int, Int>? {
        return try {
            val frame = renderer.holder?.surfaceFrame
            val frameWidth = frame?.width() ?: 0
            val frameHeight = frame?.height() ?: 0
            if (frameWidth > 0 && frameHeight > 0) {
                Pair(frameWidth, frameHeight)
            } else if (renderer.width > 0 && renderer.height > 0) {
                Pair(renderer.width, renderer.height)
            } else {
                null
            }
        } catch (_: Throwable) {
            null
        }
    }

    private val installedSurfaceCallbacks = mutableMapOf<Int, SurfaceHolder.Callback>()

    fun installSurfaceReadyCallback(
        renderer: SurfaceViewRenderer,
        logTag: String,
        onReady: () -> Unit,
        onDimensionsChanged: ((Int, Int) -> Unit)? = null,
        onDestroyed: (() -> Unit)? = null,
    ): Boolean {
        return try {
            val callback = object : SurfaceHolder.Callback {
                override fun surfaceCreated(holder: SurfaceHolder) {
                    AndroidRTCViewSupport.logD(logTag, "Surface created")
                    onReady()
                }

                override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                    AndroidRTCViewSupport.logD(logTag, "Surface changed: ${width}x${height}")
                    onDimensionsChanged?.invoke(width, height)
                    onReady()
                }

                override fun surfaceDestroyed(holder: SurfaceHolder) {
                    AndroidRTCViewSupport.logD(logTag, "Surface destroyed")
                    onDestroyed?.invoke()
                }
            }
            renderer.holder?.let { holder ->
                installedSurfaceCallbacks.remove(System.identityHashCode(renderer))?.let { previous ->
                    holder.removeCallback(previous)
                }
                holder.addCallback(callback)
                installedSurfaceCallbacks[System.identityHashCode(renderer)] = callback
            }
            if (isSurfaceReady(renderer)) {
                val dimensions = currentSurfaceDimensions(renderer)
                postToMainThread {
                    if (dimensions != null) {
                        onDimensionsChanged?.invoke(dimensions.first, dimensions.second)
                    }
                    onReady()
                }
            }
            true
        } catch (e: Exception) {
            Log.w(logTag, "Failed to setup surface callback: ${e.message}")
            false
        }
    }

    fun isLiveVideoTrack(track: AndroidVideoTrack): Boolean = track.views.isLive

    fun trackIdIfAvailable(track: AndroidVideoTrack): String? = track.trackId

    fun addTrackSink(track: AndroidVideoTrack, sink: VideoSink, logTag: String, message: String): Boolean {
        track.views.add(sink)
        logD(logTag, message)
        return true
    }

    fun removeTrackSink(track: AndroidVideoTrack, sink: VideoSink) = track.views.remove(sink)

    fun configureRenderer(
        renderer: SurfaceViewRenderer,
        mirror: Boolean,
        scalingType: RendererCommon.ScalingType = RendererCommon.ScalingType.SCALE_ASPECT_FIT
    ) {
        try {
            renderer.setMirror(mirror)
            renderer.setScalingType(scalingType)
            (renderer as? CustomSurfaceViewRenderer)?.setExtraRotation(0)
        } catch (_: Throwable) {
        }
    }

    fun initializeSurfaceRenderer(
        renderer: SurfaceViewRenderer,
        eglBase: EglBase,
        mirror: Boolean,
        releaseBeforeInit: Boolean,
        logTag: String
    ) {
        if (releaseBeforeInit) {
            try {
                renderer.clearImage()
                renderer.release()
            } catch (_: Throwable) {
                // Safe to ignore if the renderer was not initialized yet.
            }
        }
        val handlerGeneration = synchronized(rendererFirstFrameHandlerGenerations) {
            rendererFirstFrameHandlerGenerations[renderer] ?: 0
        }
        sharedCaptureEglBase = eglBase
        renderer.init(
            eglBase.eglBaseContext,
            object : RendererCommon.RendererEvents {
                override fun onFirstFrameRendered() {
                    AndroidRTCViewSupport.logD(logTag, "Renderer first frame rendered")
                    notifyRendererFirstFrame(renderer, handlerGeneration)
                    rendererFirstFrameCallback(renderer)?.invoke()
                }

                override fun onFrameResolutionChanged(width: Int, height: Int, rotation: Int) {
                    AndroidRTCViewSupport.logD(logTag, "Renderer resolution: ${width}x${height}, rot=${rotation}")
                    noteRendererFrameResolution(renderer, width, height, rotation)
                }
            }
        )
        configureRenderer(renderer, mirror)
    }

    fun registerRendererFirstFrameHandler(
        renderer: SurfaceViewRenderer,
        handlerGeneration: Int,
        onFirstFrame: (Int) -> Unit,
    ) {
        synchronized(rendererFirstFrameHandlers) {
            rendererFirstFrameHandlerGenerations[renderer] = handlerGeneration
            rendererFirstFrameHandlers[renderer] = onFirstFrame
        }
    }

    fun notifyRendererFirstFrame(renderer: SurfaceViewRenderer, handlerGeneration: Int) {
        synchronized(rendererFirstFrameHandlers) {
            val expected = rendererFirstFrameHandlerGenerations[renderer]
            if (expected != handlerGeneration) return
            rendererFirstFrameHandlers[renderer]?.invoke(handlerGeneration)
        }
    }

    fun setRendererFirstFrameCallback(renderer: SurfaceViewRenderer, callback: () -> Unit) {
        synchronized(rendererFirstFrameCallbacks) {
            rendererFirstFrameCallbacks[renderer] = callback
        }
    }

    private fun rendererFirstFrameCallback(renderer: SurfaceViewRenderer): (() -> Unit)? {
        return synchronized(rendererFirstFrameCallbacks) {
            rendererFirstFrameCallbacks[renderer]
        }
    }

    fun applyRoundedOutline(view: View, radiusDp: Float) {
        applyHostRoundedOutline(view, radiusDp)
        if (view is LocalPreviewTextureRenderer) {
            view.setLocalPreviewCornerRadiusDp(radiusDp)
        }
    }

    /// Removes a previously applied rounded outline. Renderers are pooled across Compose
    /// remounts, so a renderer that used to carry the tile outline must be reset when the
    /// outline moves to its aspect-fit host container.
    fun clearRoundedOutline(view: View) {
        applyHostRoundedOutline(view, 0f)
        if (view is LocalPreviewTextureRenderer) {
            view.setLocalPreviewCornerRadiusDp(0f)
        }
    }

    fun detachFromParent(view: View) {
        val parent = view.parent
        if (parent is ViewGroup) {
            parent.removeView(view)
        }
    }

    private val rendererAspectFitContainers =
        WeakHashMap<SurfaceViewRenderer, android.widget.FrameLayout>()
    private val localPreviewHosts =
        WeakHashMap<View, android.widget.FrameLayout>()

    private const val LAYOUT_LOCK_NONE = 0
    private const val LAYOUT_LOCK_SOLO = 1
    private const val LAYOUT_LOCK_CONFERENCE = 2

    private data class RemoteCameraScaleState(
        var forceAspectFit: Boolean = true,
        var fillWhenOrientationMatches: Boolean = false,
        /// Compose `AndroidView.update` can replay a stale 2-up `prefersAspectFit`
        /// after `applySoloFullscreenLayout` (Device3 15:18:15: mounted count=1
        /// then leftover stayed 317×564). Solo/conference apply owns this lock.
        var layoutLock: Int = LAYOUT_LOCK_NONE,
        var cornerRadiusDp: Float = 0f,
        var frameWidth: Int = 0,
        var frameHeight: Int = 0,
        var frameRotation: Int = 0,
        var lastAppliedPreferFit: Boolean? = null,
        var lastAppliedLocalWidth: Int = 0,
        var lastAppliedLocalHeight: Int = 0,
        var lastAppliedExactWidth: Int = 0,
        var lastAppliedExactHeight: Int = 0,
        var lastAppliedDeferredFill: Boolean = false,
    )

    private val rendererCameraScaleState =
        WeakHashMap<SurfaceViewRenderer, RemoteCameraScaleState>()
    private val rendererHostLayoutListenerInstalled =
        WeakHashMap<android.widget.FrameLayout, Boolean>()
    private val rendererHostLastLayoutSize =
        WeakHashMap<android.widget.FrameLayout, Pair<Int, Int>>()

    @Volatile
    private var lastSettledConferenceTileWidth = 0
    @Volatile
    private var lastSettledConferenceTileHeight = 0

    fun noteSettledConferenceTileSize(
        width: Int,
        height: Int,
        windowWidth: Int = 0,
        windowHeight: Int = 0,
    ) {
        if (!AndroidRendererLayoutPolicy.isLikelySettledSixteenByNineCell(width, height)) {
            return
        }
        if (windowWidth > 0 && windowHeight > 0
            && !AndroidRendererLayoutPolicy.conferenceCellMatchesWindow(
                width,
                height,
                windowWidth,
                windowHeight,
            )
        ) {
            return
        }
        lastSettledConferenceTileWidth = width
        lastSettledConferenceTileHeight = height
    }

    fun rememberedSettledConferenceTileSize(): Pair<Int, Int>? {
        val width = lastSettledConferenceTileWidth
        val height = lastSettledConferenceTileHeight
        if (!AndroidRendererLayoutPolicy.isLikelySettledSixteenByNineCell(width, height)) {
            return null
        }
        return Pair(width, height)
    }

    private fun uprightFrameDimensions(width: Int, height: Int, rotation: Int): Pair<Int, Int> {
        val rot = ((rotation % 360) + 360) % 360
        return if (rot == 90 || rot == 270) {
            Pair(height, width)
        } else {
            Pair(width, height)
        }
    }

    /// Mirrors ``RemoteCameraAspectPolicy.prefersAspectFit`` for the native renderer path.
    private fun prefersAspectFitForState(
        state: RemoteCameraScaleState,
        localWidth: Int,
        localHeight: Int,
    ): Boolean {
        if (state.forceAspectFit) return true
        if (!state.fillWhenOrientationMatches) return false
        val (upW, upH) = uprightFrameDimensions(
            state.frameWidth,
            state.frameHeight,
            state.frameRotation
        )
        if (upW <= 0 || upH <= 0 || localWidth <= 0 || localHeight <= 0) {
            return true
        }
        val remoteLandscape = upW > upH
        val localLandscape = localWidth > localHeight
        return remoteLandscape != localLandscape
    }

    /// Device rotation with `configChanges` updates `Configuration` before the
    /// window finishes laying out. Intermediate sizes must not flip wrap/fill or
    /// reinit EGL — that starves the shared local-preview context.
    fun windowOrientationMatchesConfiguration(view: View): Boolean {
        val orientation = view.resources.configuration.orientation
        if (orientation == Configuration.ORIENTATION_UNDEFINED ||
            orientation == Configuration.ORIENTATION_SQUARE
        ) {
            return true
        }
        val (rootWidth, rootHeight) = windowSizeForView(view)
        if (rootWidth <= 0 || rootHeight <= 0) return false
        val rootPortrait = rootHeight >= rootWidth
        return if (orientation == Configuration.ORIENTATION_PORTRAIT) {
            rootPortrait
        } else {
            !rootPortrait
        }
    }

    private fun localViewportSizeForRenderer(
        renderer: SurfaceViewRenderer,
        container: android.widget.FrameLayout,
    ): Pair<Int, Int> {
        if (container.width > 0 && container.height > 0) {
            return Pair(container.width, container.height)
        }
        // Do not guess from renderer size or display metrics. A 0×0 remount
        // treated leftover 1:1 as settled fullscreen and SCALE_ASPECT_FILL
        // (Device3 22:58: 1080×2520 → 1002×564 fill of the 16:9 cell).
        return Pair(0, 0)
    }

    fun clearRemoteCameraScaleLayoutCache(renderer: SurfaceViewRenderer) {
        synchronized(rendererCameraScaleState) {
            rendererCameraScaleState[renderer]?.let { state ->
                state.lastAppliedPreferFit = null
                state.lastAppliedLocalWidth = 0
                state.lastAppliedLocalHeight = 0
                state.lastAppliedExactWidth = 0
                state.lastAppliedExactHeight = 0
                state.lastAppliedDeferredFill = false
            }
        }
        val container = synchronized(rendererAspectFitContainers) {
            rendererAspectFitContainers[renderer]
        } ?: return
        rendererHostLastLayoutSize.remove(container)
    }

    fun remoteCameraCornerRadiusDp(renderer: SurfaceViewRenderer): Float {
        return synchronized(rendererCameraScaleState) {
            rendererCameraScaleState[renderer]?.cornerRadiusDp ?: 12f
        }
    }

    private fun ensureRemoteCameraHostContainer(
        renderer: SurfaceViewRenderer,
    ): android.widget.FrameLayout {
        val container = synchronized(rendererAspectFitContainers) {
            rendererAspectFitContainers[renderer] ?: android.widget.FrameLayout(
                renderer.context
            ).also { created ->
                created.setBackgroundColor(android.graphics.Color.BLACK)
                rendererAspectFitContainers[renderer] = created
            }
        }
        assignMatchParentLayoutParamsIfNeeded(container)
        if (rendererHostLayoutListenerInstalled[container] != true) {
            rendererHostLayoutListenerInstalled[container] = true
            container.addOnLayoutChangeListener { v, left, top, right, bottom, _, _, _, _ ->
                val host = v as? android.widget.FrameLayout ?: return@addOnLayoutChangeListener
                val newW = right - left
                val newH = bottom - top
                if (newW <= 0 || newH <= 0) return@addOnLayoutChangeListener
                val previous = rendererHostLastLayoutSize[host]
                val (windowW, windowH) = windowSizeForView(host)
                noteSettledConferenceTileSize(newW, newH, windowW, windowH)
                // Same-size OnLayout must not re-apply. Assigning layoutParams from
                // apply() would requestLayout → OnLayout → apply forever (Device3 ANR:
                // main thread 98%, GC 4–5M objects / 100MB). Re-apply when a
                // 16:9 conference cell is still FILL — MATCH_PARENT or measured
                // equal to the host (Device3 22:11:15 rejoin leftover).
                if (previous != null && previous.first == newW && previous.second == newH) {
                    val latest = synchronized(rendererCameraScaleState) {
                        rendererCameraScaleState[renderer]
                    } ?: return@addOnLayoutChangeListener
                    val conference = latest.forceAspectFit
                        || latest.layoutLock == LAYOUT_LOCK_CONFERENCE
                    val fillsHost = renderer.width == newW && renderer.height == newH
                    if (!AndroidRendererLayoutPolicy.shouldReapplyConferenceLetterboxOnSameSizeLayout(
                            forceFit = conference,
                            hostWidth = newW,
                            hostHeight = newH,
                            rendererUsesMatchParent = rendererUsesMatchParent(renderer),
                            rendererFillsHost = fillsHost,
                            windowWidth = windowW,
                            windowHeight = windowH,
                        )
                    ) {
                        return@addOnLayoutChangeListener
                    }
                }
                rendererHostLastLayoutSize[host] = Pair(newW, newH)
                val latest = synchronized(rendererCameraScaleState) {
                    rendererCameraScaleState[renderer]
                } ?: return@addOnLayoutChangeListener
                applyRemoteCameraScaleState(
                    renderer,
                    latest,
                    previousHostWidth = previous?.first,
                    previousHostHeight = previous?.second,
                    viewportWidth = newW,
                    viewportHeight = newH,
                )
            }
        }
        return container
    }

    private fun applyRemoteCameraScaleState(
        renderer: SurfaceViewRenderer,
        state: RemoteCameraScaleState,
        previousHostWidth: Int? = null,
        previousHostHeight: Int? = null,
        viewportWidth: Int? = null,
        viewportHeight: Int? = null,
    ): android.widget.FrameLayout {
        // Host container is always match-parent so landscape/portrait parents fill the screen;
        // the SurfaceView inside stays match-parent until the tile settles, then one exact
        // letterbox size (not WRAP_CONTENT remasure on every frame-resolution callback).
        val container = ensureRemoteCameraHostContainer(renderer)
        val windowMatches = windowOrientationMatchesConfiguration(container)
        val (localW, localH) = if (
            viewportWidth != null
            && viewportHeight != null
            && AndroidRendererLayoutPolicy.shouldApplyRemoteCameraScale(
                viewportWidth,
                viewportHeight,
            )
        ) {
            Pair(viewportWidth, viewportHeight)
        } else {
            localViewportSizeForRenderer(renderer, container)
        }
        if (!AndroidRendererLayoutPolicy.shouldApplyRemoteCameraScale(localW, localH)) {
            // Host is still 0×0. Do not SCALE_ASPECT_FILL. MATCH_PARENT — do not
            // keep a stale exact letterbox (Device3 22:45: applySolo left
            // 317×564). Do not guess a viewport from display metrics (lesson 60).
            if (state.forceAspectFit || state.layoutLock == LAYOUT_LOCK_CONFERENCE) {
                renderer.setScalingType(RendererCommon.ScalingType.SCALE_ASPECT_FIT)
            } else {
                renderer.setScalingType(RendererCommon.ScalingType.SCALE_ASPECT_FILL)
            }
            aspectFillContainer(renderer)
            state.lastAppliedPreferFit = null
            state.lastAppliedDeferredFill = false
            state.lastAppliedLocalWidth = 0
            state.lastAppliedLocalHeight = 0
            state.lastAppliedExactWidth = 0
            state.lastAppliedExactHeight = 0
            applyRemoteCameraCornerStyle(container, renderer, state)
            renderer.setZOrderOnTop(false)
            return container
        }
        val (windowW, windowH) = windowSizeForView(container)
        val previousW = previousHostWidth
            ?: rendererHostLastLayoutSize[container]?.first
            ?: 0
        val previousH = previousHostHeight
            ?: rendererHostLastLayoutSize[container]?.second
            ?: 0
        val conferenceForceFit = state.forceAspectFit
            || state.layoutLock == LAYOUT_LOCK_CONFERENCE
        if (AndroidRendererLayoutPolicy.shouldKeepExistingConferenceLetterbox(
                forceFit = conferenceForceFit,
                hostWidth = localW,
                hostHeight = localH,
                lastExactWidth = state.lastAppliedExactWidth,
                lastExactHeight = state.lastAppliedExactHeight,
                lastLocalWidth = state.lastAppliedLocalWidth,
                lastLocalHeight = state.lastAppliedLocalHeight,
                rendererUsesMatchParent = rendererUsesMatchParent(renderer),
                windowWidth = windowW,
                windowHeight = windowH,
                windowOrientationMatchesConfiguration = windowMatches,
            )
        ) {
            return container
        }
        val letterboxConference = windowMatches
            && AndroidRendererLayoutPolicy.shouldLetterboxSettledConferenceCell(
                forceFit = conferenceForceFit,
                hostWidth = localW,
                hostHeight = localH,
                windowWidth = windowW,
                windowHeight = windowH,
            )
        val preferFit = letterboxConference
            || prefersAspectFitForState(state, localW, localH)
        val deferWrap = if (letterboxConference) {
            false
        } else {
            AndroidRendererLayoutPolicy.shouldDeferAspectFitWrapContent(
                preferFit = preferFit,
                forceFit = conferenceForceFit,
                windowOrientationMatchesConfiguration = windowMatches,
                hostWidth = localW,
                hostHeight = localH,
                windowWidth = windowW,
                windowHeight = windowH,
                previousHostWidth = previousW,
                previousHostHeight = previousH,
            )
        }
        val (exactW, exactH) = if (preferFit && !deferWrap) {
            if (letterboxConference) {
                AndroidRendererLayoutPolicy.letterboxExactSizeForSettledConferenceCell(
                    state.frameWidth,
                    state.frameHeight,
                    state.frameRotation,
                    localW,
                    localH,
                )
            } else {
                AndroidRendererLayoutPolicy.letterboxExactSizeOrPortraitFallback(
                    state.frameWidth,
                    state.frameHeight,
                    state.frameRotation,
                    localW,
                    localH,
                )
            }
        } else {
            Pair(0, 0)
        }
        if (deferWrap) {
            if (state.forceAspectFit) {
                // Conference leftover must not SCALE_ASPECT_FILL. OnLayout of
                // the settled 16:9 cell letterboxes. FILL here cropped the
                // first remote at 1002×564 (Device3 22:58).
                // Keep MATCH_PARENT — do not retain the 1:1 exact letterbox
                // (Device3 22:16: 1080×607 child zeroed the second tile).
                if (AndroidRendererLayoutPolicy
                    .shouldResetMatchParentWhenDeferringConferenceLetterbox()
                ) {
                    renderer.setScalingType(RendererCommon.ScalingType.SCALE_ASPECT_FIT)
                    aspectFillContainer(renderer)
                    state.lastAppliedPreferFit = null
                    state.lastAppliedDeferredFill = false
                    state.lastAppliedLocalWidth = localW
                    state.lastAppliedLocalHeight = localH
                    state.lastAppliedExactWidth = 0
                    state.lastAppliedExactHeight = 0
                    applyRemoteCameraCornerStyle(container, renderer, state)
                    renderer.setZOrderOnTop(false)
                }
                return container
            }
            if (state.lastAppliedDeferredFill
                && renderer.parent === container
                && rendererUsesMatchParent(renderer)
            ) {
                return container
            }
            renderer.setScalingType(RendererCommon.ScalingType.SCALE_ASPECT_FILL)
            aspectFillContainer(renderer)
            state.lastAppliedDeferredFill = true
            state.lastAppliedPreferFit = null
            state.lastAppliedLocalWidth = localW
            state.lastAppliedLocalHeight = localH
            state.lastAppliedExactWidth = 0
            state.lastAppliedExactHeight = 0
            applyRemoteCameraCornerStyle(container, renderer, state)
            renderer.setZOrderOnTop(false)
            return container
        }
        if (AndroidRendererLayoutPolicy.shouldSkipUnchangedConferenceLetterboxApply(
                lastPreferFit = state.lastAppliedPreferFit,
                lastDeferredFill = state.lastAppliedDeferredFill,
                lastLocalWidth = state.lastAppliedLocalWidth,
                lastLocalHeight = state.lastAppliedLocalHeight,
                lastExactWidth = state.lastAppliedExactWidth,
                lastExactHeight = state.lastAppliedExactHeight,
                preferFit = preferFit,
                localWidth = localW,
                localHeight = localH,
                exactWidth = exactW,
                exactHeight = exactH,
                rendererParentIsContainer = renderer.parent === container,
                rendererUsesMatchParent = rendererUsesMatchParent(renderer),
            )
        ) {
            return container
        }
        state.lastAppliedPreferFit = preferFit
        state.lastAppliedDeferredFill = false
        state.lastAppliedLocalWidth = localW
        state.lastAppliedLocalHeight = localH
        state.lastAppliedExactWidth = exactW
        state.lastAppliedExactHeight = exactH
        val scalingType = if (preferFit) {
            RendererCommon.ScalingType.SCALE_ASPECT_FIT
        } else {
            RendererCommon.ScalingType.SCALE_ASPECT_FILL
        }
        renderer.setScalingType(scalingType)
        if (preferFit) {
            aspectFitContainer(renderer, exactWidth = exactW, exactHeight = exactH)
        } else {
            aspectFillContainer(renderer)
        }
        applyRemoteCameraCornerStyle(container, renderer, state)
        // SurfaceView must remain below the activity-content hit layer. PiP drag registration
        // belongs to the outer call tile, not this renderer: rounded conference cells are style,
        // not draggable in-app PiP windows.
        renderer.setZOrderOnTop(false)
        return container
    }

    private fun applyRemoteCameraCornerStyle(
        container: android.widget.FrameLayout,
        renderer: SurfaceViewRenderer,
        state: RemoteCameraScaleState,
    ) {
        if (state.cornerRadiusDp > 0f) {
            applyRoundedOutline(view = container, radiusDp = state.cornerRadiusDp)
            applyRoundedOutline(view = renderer, radiusDp = state.cornerRadiusDp)
        } else {
            clearRoundedOutline(view = renderer)
            clearRoundedOutline(view = container)
        }
    }

    private fun rendererUsesMatchParent(renderer: SurfaceViewRenderer): Boolean {
        val params = renderer.layoutParams ?: return false
        return params.width == ViewGroup.LayoutParams.MATCH_PARENT
            && params.height == ViewGroup.LayoutParams.MATCH_PARENT
    }

    private fun activityForView(view: View): android.app.Activity? {
        var ctx: android.content.Context? = view.context
        while (ctx is android.content.ContextWrapper) {
            if (ctx is android.app.Activity) return ctx
            ctx = ctx.baseContext
        }
        return ctx as? android.app.Activity
    }

    /// Activity / display window — not `view.rootView`. Compose AndroidView
    /// roots the leftover in the 16:9 cell (1002×564). Treating that as the
    /// window makes `isLikelyFullscreenHost` true and MATCH_PARENT-FILLs
    /// (Device3 10:55 / 14:39: BLAST reject 1002×564). Reject tile-sized
    /// candidates even if they came from decor during a remount.
    fun windowSizeForView(view: View): Pair<Int, Int> {
        val metrics = view.resources.displayMetrics
        val displayW = metrics.widthPixels
        val displayH = metrics.heightPixels
        val orientation = view.resources.configuration.orientation
        fun isPlausibleWindow(width: Int, height: Int): Boolean {
            if (width <= 0 || height <= 0) return false
            if (AndroidRendererLayoutPolicy.isLikelySettledSixteenByNineCell(width, height)) {
                return false
            }
            if (displayW > 0 && displayH > 0) {
                val matchesDisplay = AndroidRendererLayoutPolicy.isLikelyFullscreenHost(
                    width,
                    height,
                    displayW,
                    displayH,
                ) || AndroidRendererLayoutPolicy.isLikelyFullscreenHost(
                    width,
                    height,
                    displayH,
                    displayW,
                )
                if (!matchesDisplay) return false
            }
            if (orientation == Configuration.ORIENTATION_PORTRAIT && height < width) {
                return false
            }
            if (orientation == Configuration.ORIENTATION_LANDSCAPE && width < height) {
                return false
            }
            return true
        }
        val decor = activityForView(view)?.window?.decorView
        if (decor != null && isPlausibleWindow(decor.width, decor.height)) {
            return Pair(decor.width, decor.height)
        }
        if (isPlausibleWindow(displayW, displayH)) {
            return Pair(displayW, displayH)
        }
        if (isPlausibleWindow(displayH, displayW)) {
            return Pair(displayH, displayW)
        }
        if (displayW > 0 && displayH > 0) {
            return Pair(displayW, displayH)
        }
        return Pair(0, 0)
    }

    /// Assigning `layoutParams` always requestLayouts. Skip when already match-parent.
    private fun assignMatchParentLayoutParamsIfNeeded(view: View) {
        val existing = view.layoutParams
        if (existing != null
            && existing.width == ViewGroup.LayoutParams.MATCH_PARENT
            && existing.height == ViewGroup.LayoutParams.MATCH_PARENT
        ) {
            return
        }
        val params = existing ?: ViewGroup.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT,
        )
        params.width = ViewGroup.LayoutParams.MATCH_PARENT
        params.height = ViewGroup.LayoutParams.MATCH_PARENT
        view.layoutParams = params
    }

    /// EglRenderer always crops the frame to the renderer view's layout aspect ratio, so a
    /// SurfaceViewRenderer measured EXACTLY (Compose fillMaxSize) aspect-fills regardless of
    /// setScalingType(SCALE_ASPECT_FIT). Hosting the renderer at one exact fitted size
    /// (or WRAP_CONTENT before the first frame) inside a black match-parent container
    /// letterboxes like Apple. Exact pixels avoid VideoLayoutMeasure oscillating
    /// 317↔1002 on every `onFrameResolutionChanged`.
    fun aspectFitContainer(
        renderer: SurfaceViewRenderer,
        exactWidth: Int = 0,
        exactHeight: Int = 0,
    ): android.widget.FrameLayout {
        val container = synchronized(rendererAspectFitContainers) {
            rendererAspectFitContainers[renderer] ?: android.widget.FrameLayout(
                renderer.context
            ).also { created ->
                created.setBackgroundColor(android.graphics.Color.BLACK)
                rendererAspectFitContainers[renderer] = created
            }
        }
        val childWidth = if (exactWidth > 0) exactWidth else ViewGroup.LayoutParams.WRAP_CONTENT
        val childHeight = if (exactHeight > 0) exactHeight else ViewGroup.LayoutParams.WRAP_CONTENT
        if (renderer.parent !== container) {
            detachFromParent(renderer)
            container.addView(
                renderer,
                android.widget.FrameLayout.LayoutParams(
                    childWidth,
                    childHeight,
                    android.view.Gravity.CENTER
                )
            )
        } else {
            (renderer.layoutParams as? android.widget.FrameLayout.LayoutParams)?.let { params ->
                if (params.width != childWidth
                    || params.height != childHeight
                    || params.gravity != android.view.Gravity.CENTER
                ) {
                    params.width = childWidth
                    params.height = childHeight
                    params.gravity = android.view.Gravity.CENTER
                    renderer.layoutParams = params
                }
            }
        }
        return container
    }

    fun aspectFitContainerOrNull(renderer: SurfaceViewRenderer): android.widget.FrameLayout? {
        return synchronized(rendererAspectFitContainers) { rendererAspectFitContainers[renderer] }
    }

    /// Solo fullscreen remote: match-parent host so EglRenderer aspect-fills the device
    /// orientation. Multi-remote tiles keep [aspectFitContainer] letterboxing.
    fun aspectFillContainer(renderer: SurfaceViewRenderer): android.widget.FrameLayout {
        val container = synchronized(rendererAspectFitContainers) {
            rendererAspectFitContainers[renderer] ?: android.widget.FrameLayout(
                renderer.context
            ).also { created ->
                created.setBackgroundColor(android.graphics.Color.BLACK)
                rendererAspectFitContainers[renderer] = created
            }
        }
        assignMatchParentLayoutParamsIfNeeded(container)
        if (renderer.parent !== container) {
            detachFromParent(renderer)
            container.addView(
                renderer,
                android.widget.FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    android.view.Gravity.CENTER
                )
            )
        } else {
            (renderer.layoutParams as? android.widget.FrameLayout.LayoutParams)?.let { params ->
                if (params.width != ViewGroup.LayoutParams.MATCH_PARENT
                    || params.height != ViewGroup.LayoutParams.MATCH_PARENT
                ) {
                    params.width = ViewGroup.LayoutParams.MATCH_PARENT
                    params.height = ViewGroup.LayoutParams.MATCH_PARENT
                    params.gravity = android.view.Gravity.CENTER
                    renderer.layoutParams = params
                }
            }
        }
        return container
    }

    /// Shared host for remote camera Compose tiles.
    ///
    /// - `prefersAspectFit`: multi-remote grids always letterbox.
    /// - `fillWhenOrientationMatches`: solo fullscreen fills only when remote upright
    ///   orientation matches the local viewport (otherwise letterbox).
    fun remoteCameraHostContainer(
        renderer: SurfaceViewRenderer,
        prefersAspectFit: Boolean,
        cornerRadiusDp: Float,
        fillWhenOrientationMatches: Boolean = !prefersAspectFit,
    ): android.widget.FrameLayout {
        val state = synchronized(rendererCameraScaleState) {
            rendererCameraScaleState.getOrPut(renderer) { RemoteCameraScaleState() }.also {
                val nextForceFit = when (it.layoutLock) {
                    LAYOUT_LOCK_SOLO -> false
                    LAYOUT_LOCK_CONFERENCE -> true
                    else -> prefersAspectFit
                }
                val nextMatchFill = when (it.layoutLock) {
                    LAYOUT_LOCK_SOLO -> true
                    LAYOUT_LOCK_CONFERENCE -> false
                    else -> fillWhenOrientationMatches && !prefersAspectFit
                }
                if (it.forceAspectFit != nextForceFit
                    || it.fillWhenOrientationMatches != nextMatchFill
                    || it.cornerRadiusDp != cornerRadiusDp
                ) {
                    it.lastAppliedPreferFit = null
                    it.lastAppliedLocalWidth = 0
                    it.lastAppliedLocalHeight = 0
                    it.lastAppliedExactWidth = 0
                    it.lastAppliedExactHeight = 0
                    it.lastAppliedDeferredFill = false
                }
                it.forceAspectFit = nextForceFit
                it.fillWhenOrientationMatches = nextMatchFill
                it.cornerRadiusDp = cornerRadiusDp
            }
        }
        return applyRemoteCameraScaleState(renderer, state)
    }

    /// 1-up ↔ N-up apply owns scale. Compose `update` must not replay the
    /// previous grid's `prefersAspectFit` onto the leftover tile.
    fun remoteCameraLayoutLock(renderer: SurfaceViewRenderer): Int {
        return synchronized(rendererCameraScaleState) {
            rendererCameraScaleState[renderer]?.layoutLock ?: LAYOUT_LOCK_NONE
        }
    }

    fun remoteCameraConferenceLockFillsHost(
        renderer: SurfaceViewRenderer,
        layoutLock: Int,
    ): Boolean {
        return layoutLock == LAYOUT_LOCK_CONFERENCE && rendererUsesMatchParent(renderer)
    }

    fun remoteCameraRendererUsesMatchParent(renderer: SurfaceViewRenderer): Boolean {
        return rendererUsesMatchParent(renderer)
    }

    fun setRemoteCameraLayoutLock(renderer: SurfaceViewRenderer, conference: Boolean) {
        synchronized(rendererCameraScaleState) {
            rendererCameraScaleState.getOrPut(renderer) { RemoteCameraScaleState() }.also {
                it.layoutLock = if (conference) LAYOUT_LOCK_CONFERENCE else LAYOUT_LOCK_SOLO
                it.forceAspectFit = conference
                it.fillWhenOrientationMatches = !conference
            }
        }
    }

    /// Compose tile settled at 16:9. Use that size — not leftover 1:1
    /// `container.width` — so the first remote letterboxes to 317×564.
    fun shouldKeepExistingConferenceLetterbox(
        renderer: SurfaceViewRenderer,
        hostWidth: Int,
        hostHeight: Int,
    ): Boolean {
        val state = synchronized(rendererCameraScaleState) {
            rendererCameraScaleState[renderer]
        } ?: return false
        val conference = state.forceAspectFit || state.layoutLock == LAYOUT_LOCK_CONFERENCE
        val (windowW, windowH) = windowSizeForView(renderer)
        return AndroidRendererLayoutPolicy.shouldKeepExistingConferenceLetterbox(
            forceFit = conference,
            hostWidth = hostWidth,
            hostHeight = hostHeight,
            lastExactWidth = state.lastAppliedExactWidth,
            lastExactHeight = state.lastAppliedExactHeight,
            lastLocalWidth = state.lastAppliedLocalWidth,
            lastLocalHeight = state.lastAppliedLocalHeight,
            rendererUsesMatchParent = rendererUsesMatchParent(renderer),
            windowWidth = windowW,
            windowHeight = windowH,
            windowOrientationMatchesConfiguration = windowOrientationMatchesConfiguration(renderer),
        )
    }

    fun maybeLetterboxConferenceSurface(
        renderer: SurfaceViewRenderer,
        surfaceWidth: Int,
        surfaceHeight: Int,
    ): Boolean {
        val state = synchronized(rendererCameraScaleState) {
            rendererCameraScaleState[renderer]
        }
        val forceFit = state?.forceAspectFit == true
            || state?.layoutLock == LAYOUT_LOCK_CONFERENCE
        val soloLocked = state?.layoutLock == LAYOUT_LOCK_SOLO
        val (windowW, windowH) = windowSizeForView(renderer)
        noteSettledConferenceTileSize(surfaceWidth, surfaceHeight, windowW, windowH)
        if (!windowOrientationMatchesConfiguration(renderer)) {
            return false
        }
        if (!AndroidRendererLayoutPolicy.shouldLetterboxConferenceSurface(
                forceFit = forceFit,
                soloLocked = soloLocked,
                surfaceWidth = surfaceWidth,
                surfaceHeight = surfaceHeight,
                rendererUsesMatchParent = rendererUsesMatchParent(renderer),
                windowWidth = windowW,
                windowHeight = windowH,
            )
        ) {
            return false
        }
        return applyConferenceLetterboxForComposeTile(
            renderer = renderer,
            tileWidthPx = surfaceWidth,
            tileHeightPx = surfaceHeight,
        )
    }

    fun applyConferenceLetterboxForComposeTile(
        renderer: SurfaceViewRenderer,
        tileWidthPx: Int,
        tileHeightPx: Int,
    ): Boolean {
        val (windowW, windowH) = windowSizeForView(renderer)
        if (!windowOrientationMatchesConfiguration(renderer)) {
            return false
        }
        if (!AndroidRendererLayoutPolicy.shouldApplyConferenceLetterboxForComposeTile(
                tileWidthPx,
                tileHeightPx,
                windowW,
                windowH,
            )
        ) {
            return false
        }
        noteSettledConferenceTileSize(tileWidthPx, tileHeightPx, windowW, windowH)
        setRemoteCameraLayoutLock(renderer, conference = true)
        val state = synchronized(rendererCameraScaleState) {
            rendererCameraScaleState[renderer]
        } ?: return false
        applyRemoteCameraScaleState(
            renderer,
            state,
            viewportWidth = tileWidthPx,
            viewportHeight = tileHeightPx,
        )
        if (AndroidRendererLayoutPolicy.shouldForceConferenceLetterboxExactSize(
                rendererUsesMatchParent = rendererUsesMatchParent(renderer),
                rendererWidth = renderer.width,
                rendererHeight = renderer.height,
                tileWidth = tileWidthPx,
                tileHeight = tileHeightPx,
                windowWidth = windowW,
                windowHeight = windowH,
            )
        ) {
            forceConferenceLetterboxExactSize(renderer, state, tileWidthPx, tileHeightPx)
        }
        return !rendererUsesMatchParent(renderer)
    }

    private fun forceConferenceLetterboxExactSize(
        renderer: SurfaceViewRenderer,
        state: RemoteCameraScaleState,
        tileWidthPx: Int,
        tileHeightPx: Int,
    ) {
        val (exactW, exactH) = AndroidRendererLayoutPolicy.letterboxExactSizeForSettledConferenceCell(
            state.frameWidth,
            state.frameHeight,
            state.frameRotation,
            tileWidthPx,
            tileHeightPx,
        )
        if (exactW <= 0 || exactH <= 0) return
        renderer.setScalingType(RendererCommon.ScalingType.SCALE_ASPECT_FIT)
        aspectFitContainer(renderer, exactWidth = exactW, exactHeight = exactH)
        state.lastAppliedPreferFit = true
        state.lastAppliedDeferredFill = false
        state.lastAppliedLocalWidth = tileWidthPx
        state.lastAppliedLocalHeight = tileHeightPx
        state.lastAppliedExactWidth = exactW
        state.lastAppliedExactHeight = exactH
    }

    private fun noteRendererFrameResolution(
        renderer: SurfaceViewRenderer,
        width: Int,
        height: Int,
        rotation: Int,
    ) {
        val state = synchronized(rendererCameraScaleState) {
            rendererCameraScaleState[renderer]
        } ?: return
        val previousWidth = state.frameWidth
        val previousHeight = state.frameHeight
        val previousRotation = state.frameRotation
        val orientationChanged =
            previousWidth != width
                || previousHeight != height
                || previousRotation != rotation
        state.frameWidth = width
        state.frameHeight = height
        state.frameRotation = rotation
        if (orientationChanged) {
            val (previousUpW, previousUpH) = uprightFrameDimensions(
                previousWidth,
                previousHeight,
                previousRotation,
            )
            val (nextUpW, nextUpH) = uprightFrameDimensions(width, height, rotation)
            val previousClassKnown = previousUpW > 0 && previousUpH > 0
            val orientationClassChanged = !previousClassKnown
                || (previousUpW > previousUpH) != (nextUpW > nextUpH)
            if (orientationClassChanged) {
                state.lastAppliedPreferFit = null
                state.lastAppliedExactWidth = 0
                state.lastAppliedExactHeight = 0
            }
        }
        postToMainThread {
            applyRemoteCameraScaleState(renderer, state)
        }
    }

    fun clearRendererImage(renderer: SurfaceViewRenderer) {
        try {
            renderer.clearImage()
        } catch (_: Exception) {
            // Ignore if the GL context was already destroyed.
        }
    }

    fun setZOrderMediaOverlay(renderer: SurfaceViewRenderer) {
        renderer.setZOrderMediaOverlay(true)
    }

    /// Local preview host. The preview is a SurfaceView media overlay so it
    /// does not composite through TextureView on top of the remote hole-punch
    /// (Device3 16:20: 30/0/30 TextureBuffer still looked skippy).
    /// Corners are drawn by `RoundedRectGlDrawer` (public EGL). Do not call
    /// hidden SurfaceView / SurfaceControl corner APIs (lesson 17, 2026-08-26).
    fun localPreviewHostContainer(
        previewView: View,
        cornerRadiusDp: Float,
    ): android.widget.FrameLayout {
        val host = synchronized(localPreviewHosts) {
            localPreviewHosts[previewView] ?: android.widget.FrameLayout(previewView.context).also { created ->
                created.setBackgroundColor(android.graphics.Color.TRANSPARENT)
                localPreviewHosts[previewView] = created
            }
        }
        assignMatchParentLayoutParamsIfNeeded(host)
        if (previewView.parent !== host) {
            detachFromParent(previewView)
            host.addView(
                previewView,
                android.widget.FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT
                )
            )
        }
        if (cornerRadiusDp > 0f) {
            applyRoundedOutline(view = previewView, radiusDp = cornerRadiusDp)
            applyRoundedOutline(view = host, radiusDp = cornerRadiusDp)
            AndroidCallChromeNativeSupport.attachNativeCallChromeDrag(
                seed = host,
                key = "local",
                enableTap = false,
                edgeDp = 20f,
            )
        } else {
            clearRoundedOutline(view = previewView)
            clearRoundedOutline(view = host)
        }
        return host
    }

    fun localPreviewHostOrNull(previewView: View): android.widget.FrameLayout? {
        return synchronized(localPreviewHosts) { localPreviewHosts[previewView] }
    }

    /// Local PiP sinks that receive camera frames before sender limits.
    /// Binding preview to the send `VideoTrack` inherits encoder fps (Device3: 7 fps
    /// received / 0 dropped while the camera stayed at 15).
    private val localPreviewCaptureSinks =
        java.util.Collections.synchronizedMap(WeakHashMap<VideoSink, Boolean>())

    fun addLocalPreviewCaptureSink(sink: VideoSink) {
        synchronized(localPreviewCaptureSinks) {
            localPreviewCaptureSinks[sink] = true
        }
    }

    fun removeLocalPreviewCaptureSink(sink: VideoSink) {
        synchronized(localPreviewCaptureSinks) {
            localPreviewCaptureSinks.remove(sink)
        }
    }

    fun hasLocalPreviewCaptureSink(sink: VideoSink): Boolean {
        synchronized(localPreviewCaptureSinks) {
            return localPreviewCaptureSinks.containsKey(sink)
        }
    }

    fun deliverLocalPreviewCaptureFrame(frame: VideoFrame) {
        val sinks: Array<VideoSink>
        synchronized(localPreviewCaptureSinks) {
            if (localPreviewCaptureSinks.isEmpty()) return
            sinks = localPreviewCaptureSinks.keys.toTypedArray()
        }
        for (sink in sinks) {
            try {
                sink.onFrame(frame)
            } catch (_: Throwable) {
            }
        }
    }

    fun removeLocalPreviewHost(previewView: View) {
        synchronized(localPreviewHosts) {
            localPreviewHosts.remove(previewView)
        }
    }

    fun initializeLocalPreviewTexture(
        previewView: LocalPreviewTextureRenderer,
        eglBase: EglBase,
        mirror: Boolean,
    ) {
        sharedCaptureEglBase = eglBase
        previewView.initialize(eglBase, mirror)
    }

    fun postToMainThread(action: () -> Unit) {
        Handler(Looper.getMainLooper()).post { action() }
    }

    fun runOnMainThreadSync(action: () -> Boolean): Boolean {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            return action()
        }
        val latch = java.util.concurrent.CountDownLatch(1)
        val result = booleanArrayOf(false)
        Handler(Looper.getMainLooper()).post {
            try {
                result[0] = action()
            } finally {
                latch.countDown()
            }
        }
        try {
            latch.await()
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
        return result[0]
    }

    fun runOnMainThreadSyncStringNullable(action: () -> String?): String? {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            return action()
        }
        val latch = java.util.concurrent.CountDownLatch(1)
        val result = arrayOf<String?>(null)
        Handler(Looper.getMainLooper()).post {
            try {
                result[0] = action()
            } finally {
                latch.countDown()
            }
        }
        try {
            latch.await()
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
        return result[0]
    }

    fun runOnMainThreadSyncInt(action: () -> Int): Int {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            return action()
        }
        val latch = java.util.concurrent.CountDownLatch(1)
        val result = intArrayOf(0)
        Handler(Looper.getMainLooper()).post {
            try {
                result[0] = action()
            } finally {
                latch.countDown()
            }
        }
        try {
            latch.await()
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
        return result[0]
    }

    fun runOnMainThreadSyncUnit(action: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            action()
            return
        }
        val latch = java.util.concurrent.CountDownLatch(1)
        Handler(Looper.getMainLooper()).post {
            try {
                action()
            } finally {
                latch.countDown()
            }
        }
        try {
            latch.await()
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
    }

    fun logSurfaceRendererInitFailure() {
        Log.e("AndroidRTCClient", "Surface renderer init failed; keeping Compose alive")
    }
}

/// Rounds the local overlay in the public EGL path. `clipToOutline` cannot
/// clip a `setZOrderMediaOverlay` hole-punch, and both `SurfaceView` /
/// `SurfaceControl.Transaction` corner APIs are missing from compileSdk 36
/// stubs (hidden; reflection denied). Translucent corners show the remote
/// video underneath.
internal class RoundedRectGlDrawer : RendererCommon.GlDrawer {
    @Volatile
    var radiusPx: Float = 0f

    @Volatile
    var soften: Float = 0f

    private var oesShader: ShaderProgram? = null
    private var rgbShader: ShaderProgram? = null
    private var yuvShader: ShaderProgram? = null

    override fun drawOes(
        oesTextureId: Int,
        texMatrix: FloatArray,
        frameWidth: Int,
        frameHeight: Int,
        viewportX: Int,
        viewportY: Int,
        viewportWidth: Int,
        viewportHeight: Int,
    ) {
        val shader = oesShader ?: createShader(ShaderKind.OES).also { oesShader = it }
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, oesTextureId)
        draw(shader, texMatrix, viewportX, viewportY, viewportWidth, viewportHeight)
        GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, 0)
    }

    override fun drawRgb(
        textureId: Int,
        texMatrix: FloatArray,
        frameWidth: Int,
        frameHeight: Int,
        viewportX: Int,
        viewportY: Int,
        viewportWidth: Int,
        viewportHeight: Int,
    ) {
        val shader = rgbShader ?: createShader(ShaderKind.RGB).also { rgbShader = it }
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, textureId)
        draw(shader, texMatrix, viewportX, viewportY, viewportWidth, viewportHeight)
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, 0)
    }

    override fun drawYuv(
        yuvTextures: IntArray,
        texMatrix: FloatArray,
        frameWidth: Int,
        frameHeight: Int,
        viewportX: Int,
        viewportY: Int,
        viewportWidth: Int,
        viewportHeight: Int,
    ) {
        val shader = yuvShader ?: createShader(ShaderKind.YUV).also { yuvShader = it }
        var unit = 0
        while (unit < 3) {
            GLES20.glActiveTexture(GLES20.GL_TEXTURE0 + unit)
            GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, yuvTextures[unit])
            unit += 1
        }
        draw(shader, texMatrix, viewportX, viewportY, viewportWidth, viewportHeight)
        unit = 0
        while (unit < 3) {
            GLES20.glActiveTexture(GLES20.GL_TEXTURE0 + unit)
            GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, 0)
            unit += 1
        }
    }

    override fun release() {
        oesShader?.release()
        rgbShader?.release()
        yuvShader?.release()
        oesShader = null
        rgbShader = null
        yuvShader = null
    }

    private fun draw(
        shader: ShaderProgram,
        texMatrix: FloatArray,
        viewportX: Int,
        viewportY: Int,
        viewportWidth: Int,
        viewportHeight: Int,
    ) {
        GLES20.glEnable(GLES20.GL_BLEND)
        GLES20.glBlendFunc(GLES20.GL_SRC_ALPHA, GLES20.GL_ONE_MINUS_SRC_ALPHA)
        GLES20.glViewport(viewportX, viewportY, viewportWidth, viewportHeight)
        GLES20.glClearColor(0f, 0f, 0f, 0f)
        GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT)
        shader.shader.useProgram()
        GLES20.glUniformMatrix4fv(shader.texMatLoc, 1, false, texMatrix, 0)
        GLES20.glUniform1f(shader.radiusLoc, radiusPx)
        GLES20.glUniform1f(shader.softenLoc, if (soften > 0.5f) 1f else 0f)
        GLES20.glUniform2f(shader.originLoc, viewportX.toFloat(), viewportY.toFloat())
        GLES20.glUniform2f(shader.sizeLoc, viewportWidth.toFloat(), viewportHeight.toFloat())
        shader.shader.setVertexAttribArray("in_pos", 2, NDC)
        shader.shader.setVertexAttribArray("in_tc", 2, TEX)
        GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        GLES20.glDisable(GLES20.GL_BLEND)
        GlUtil.checkNoGLES2Error("RoundedRectGlDrawer.draw")
    }

    private fun createShader(kind: ShaderKind): ShaderProgram {
        val shader = GlShader(VERTEX, fragmentSource(kind))
        shader.useProgram()
        when (kind) {
            ShaderKind.YUV -> {
                GLES20.glUniform1i(shader.getUniformLocation("y_tex"), 0)
                GLES20.glUniform1i(shader.getUniformLocation("u_tex"), 1)
                GLES20.glUniform1i(shader.getUniformLocation("v_tex"), 2)
            }
            ShaderKind.OES, ShaderKind.RGB -> {
                GLES20.glUniform1i(shader.getUniformLocation("tex"), 0)
            }
        }
        return ShaderProgram(
            shader = shader,
            texMatLoc = shader.getUniformLocation("tex_mat"),
            radiusLoc = shader.getUniformLocation("uRadiusPx"),
            softenLoc = shader.getUniformLocation("uSoften"),
            originLoc = shader.getUniformLocation("uViewportOrigin"),
            sizeLoc = shader.getUniformLocation("uViewportSize"),
        )
    }

    internal class ShaderProgram(
        val shader: GlShader,
        val texMatLoc: Int,
        val radiusLoc: Int,
        val softenLoc: Int,
        val originLoc: Int,
        val sizeLoc: Int,
    ) {
        fun release() {
            shader.release()
        }
    }

    private enum class ShaderKind { OES, RGB, YUV }

    companion object {
        private val NDC: FloatBuffer = GlUtil.createFloatBuffer(
            floatArrayOf(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f)
        )
        private val TEX: FloatBuffer = GlUtil.createFloatBuffer(
            floatArrayOf(0f, 0f, 1f, 0f, 0f, 1f, 1f, 1f)
        )
        private const val VERTEX =
            "varying vec2 tc;\n" +
                "attribute vec4 in_pos;\n" +
                "attribute vec4 in_tc;\n" +
                "uniform mat4 tex_mat;\n" +
                "void main() {\n" +
                "  gl_Position = in_pos;\n" +
                "  tc = (tex_mat * in_tc).xy;\n" +
                "}\n"
        private const val ROUNDED_ALPHA =
            "uniform float uRadiusPx;\n" +
                "uniform float uSoften;\n" +
                "uniform vec2 uViewportOrigin;\n" +
                "uniform vec2 uViewportSize;\n" +
                "float roundedAlpha() {\n" +
                "  if (uRadiusPx <= 0.5) return 1.0;\n" +
                "  vec2 p = gl_FragCoord.xy - uViewportOrigin;\n" +
                "  vec2 halfSize = uViewportSize * 0.5;\n" +
                "  vec2 q = abs(p - halfSize) - halfSize + vec2(uRadiusPx);\n" +
                "  float dist = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - uRadiusPx;\n" +
                "  return 1.0 - smoothstep(-0.75, 0.75, dist);\n" +
                "}\n"

        private fun fragmentSource(kind: ShaderKind): String {
            val mapped = when (kind) {
                ShaderKind.OES -> AppearanceSoftenShader.Kind.OES
                ShaderKind.RGB -> AppearanceSoftenShader.Kind.RGB
                ShaderKind.YUV -> AppearanceSoftenShader.Kind.YUV
            }
            return AppearanceSoftenShader.fragmentSource(mapped, rounded = true)
        }
    }
}

/// Local preview is a SurfaceView media overlay. TextureView over the
/// full-screen remote hole-punch still skipped at 30/0/30 (Device3 16:20).
/// clipToOutline does not clip the hole-punch. Round in `RoundedRectGlDrawer`.
class LocalPreviewTextureRenderer(
    context: android.content.Context,
) : SurfaceView(context), VideoSink, SurfaceHolder.Callback {
    private val eglRenderer = EglRenderer("LocalPreview")
    private val roundedDrawer = RoundedRectGlDrawer()
    private var eglReady = false
    private var surfaceBound = false
    private var pendingMirror = true
    private var loggedFirstPreviewFrame = false
    private var cornerRadiusDp = 12f
    private var loggedGlSoften: Boolean? = null
    var onReady: (() -> Unit)? = null

    init {
        // Above the remote SurfaceView, below call chrome. Must be set before
        // the holder surface exists. TRANSLUCENT so GL corner alpha composites.
        setZOrderMediaOverlay(true)
        holder.setFormat(PixelFormat.TRANSLUCENT)
        holder.addCallback(this)
    }

    fun initialize(eglBase: EglBase, mirror: Boolean) {
        pendingMirror = mirror
        syncDrawerRadius()
        syncDrawerSoften()
        if (!eglReady) {
            eglRenderer.init(eglBase.eglBaseContext, EglBase.CONFIG_RGBA, roundedDrawer)
            eglReady = true
        }
        AndroidRTCViewSupport.logD(
            "AndroidPreviewCaptureView",
            "LocalPreviewInitializing EglRenderer sharedEgl=true compositor=SurfaceView corner=GlRoundedRect",
        )
        eglRenderer.setMirror(mirror)
        tryBindSurface()
        if (isReady()) {
            onReady?.invoke()
        }
    }

    fun setLocalPreviewCornerRadiusDp(radiusDp: Float) {
        cornerRadiusDp = radiusDp
        syncDrawerRadius()
    }

    private fun syncDrawerRadius() {
        val density = resources.displayMetrics.density
        val next = cornerRadiusDp * density
        if (kotlin.math.abs(roundedDrawer.radiusPx - next) > 0.5f) {
            roundedDrawer.radiusPx = next
            AndroidRTCViewSupport.logD(
                "AndroidPreviewCaptureView",
                "LocalPreview surface cornerRadiusPx=$next via=GlRoundedRect",
            )
        } else {
            roundedDrawer.radiusPx = next
        }
    }

    private fun syncDrawerSoften() {
        val enabled = AndroidCaptureUIPreferenceCache.isVideoAppearanceSofteningEnabled()
        roundedDrawer.soften = if (enabled) 1f else 0f
        if (loggedGlSoften != enabled) {
            loggedGlSoften = enabled
            AndroidRTCViewSupport.logD(
                "AndroidPreviewCaptureView",
                "LocalPreview glSoften=$enabled via=GlRoundedRect",
            )
        }
    }

    fun currentMirror(): Boolean = pendingMirror

    fun setMirror(mirror: Boolean) {
        pendingMirror = mirror
        if (eglReady) {
            eglRenderer.setMirror(mirror)
        }
    }

    fun releaseRenderer() {
        AndroidRTCViewSupport.logD("AndroidPreviewCaptureView", "LocalPreviewTextureRenderer.releaseRenderer eglReady=$eglReady")
        try {
            eglRenderer.release()
        } catch (_: Throwable) {
        }
        eglReady = false
        surfaceBound = false
        loggedFirstPreviewFrame = false
        loggedGlSoften = null
    }

    fun isReady(): Boolean {
        return eglReady && surfaceBound && width > 0 && height > 0
    }

    override fun onFrame(frame: VideoFrame) {
        if (!eglReady) return
        syncDrawerSoften()
        if (!loggedFirstPreviewFrame) {
            loggedFirstPreviewFrame = true
            val kind = when (frame.buffer) {
                is VideoFrame.TextureBuffer -> "TextureBuffer"
                else -> "I420"
            }
            AndroidRTCViewSupport.logD(
                "AndroidPreviewCaptureView",
                "LocalPreview first frame buffer=$kind rotation=${frame.rotation} " +
                    "${frame.buffer.width}x${frame.buffer.height}",
            )
        }
        eglRenderer.onFrame(frame)
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        syncDrawerRadius()
        if (eglReady) {
            tryBindSurface()
            if (isReady()) {
                onReady?.invoke()
            }
        }
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        syncDrawerRadius()
        if (width > 0 && height > 0) {
            eglRenderer.setLayoutAspectRatio(width.toFloat() / height.toFloat())
        }
        if (eglReady) {
            tryBindSurface()
            if (isReady()) {
                onReady?.invoke()
            }
        }
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        surfaceBound = false
        if (eglReady) {
            try {
                eglRenderer.releaseEglSurface()
            } catch (_: Throwable) {
            }
        }
    }

    private fun tryBindSurface() {
        if (!eglReady || surfaceBound) return
        val surface = holder.surface ?: return
        if (!surface.isValid) return
        try {
            eglRenderer.createEglSurface(surface)
            eglRenderer.clearImage(0f, 0f, 0f, 0f)
            surfaceBound = true
        } catch (_: Throwable) {
        }
    }
}

class AndroidPreviewCaptureViewNative(
    private val client: AndroidCallMedia,
) {
    /// Unused leftover SurfaceView. Not in the view hierarchy. Unregister +
    /// release happen here in Kotlin — do not read this through Skip Swift
    /// after client shutdown (JNI getter SIGTRAPs).
    val surfaceViewRenderer: SurfaceViewRenderer =
        AndroidRTCViewSupport.createSurfaceViewRenderer(
            normalizeToUpright = false,
            logTag = "ANDROIDPREVIEWCAPTUREVIEW"
        )

    val previewDisplayView: LocalPreviewTextureRenderer =
        LocalPreviewTextureRenderer(ProcessInfo.processInfo.androidContext)

    private var pendingTrack: AndroidVideoTrack? = null
    private var previewWantsCaptureFanout = false
    private var localOutlineRadiusDp = 12f
    private var released = false

    init {
        previewDisplayView.onReady = {
            applyLocalPreviewRoundedOutline()
            // Size-changed / available must not rebind after mute or detach.
            if (previewWantsCaptureFanout) {
                bindLocalPreviewCaptureFanout()
            }
        }
    }

    fun initializePreview(eglBase: EglBase, mirror: Boolean) {
        AndroidRTCViewSupport.logD(
            "AndroidPreviewCaptureView",
            "initializePreview sidecar",
        )
        previewDisplayView.initialize(eglBase, mirror)
        if (previewWantsCaptureFanout && previewDisplayView.isReady()) {
            bindLocalPreviewCaptureFanout()
        }
    }

    fun setMirror(mirrored: Boolean) {
        previewDisplayView.setMirror(mirrored)
    }

    fun setHidden(hidden: Boolean) {
        if (released) return
        val onMainThread = Looper.myLooper() == Looper.getMainLooper()
        val applyHidden = applyHidden@{
            if (released) return@applyHidden
            AndroidRTCViewSupport.setViewHiddenForCallChromeMinimize(
                view = previewDisplayView,
                hidden = hidden,
                logTag = "AndroidPreviewCaptureView"
            )
            AndroidRTCViewSupport.localPreviewHostOrNull(previewDisplayView)?.let { host ->
                AndroidRTCViewSupport.setViewHiddenForCallChromeMinimize(
                    view = host,
                    hidden = hidden,
                    logTag = "AndroidPreviewCaptureView"
                )
            }
        }
        if (onMainThread) {
            applyHidden()
        } else {
            Handler(Looper.getMainLooper()).post { applyHidden() }
        }
    }

    fun releaseLocalPreviewEgl() {
        release()
    }

    fun release() {
        previewWantsCaptureFanout = false
        pendingTrack = null
        AndroidRTCViewSupport.removeLocalPreviewCaptureSink(previewDisplayView)
        setHidden(true)
        AndroidRTCViewSupport.detachFromParent(previewDisplayView)
        AndroidRTCViewSupport.localPreviewHostOrNull(previewDisplayView)?.let { host ->
            AndroidRTCViewSupport.detachFromParent(host)
        }
        AndroidRTCViewSupport.removeLocalPreviewHost(previewDisplayView)
        released = true
        try {
            if (client.removeRendererIfTracked(surfaceViewRenderer)) {
                AndroidRTCViewSupport.logD(
                    "AndroidPreviewCaptureView",
                    "unregistered leftover local SurfaceView from client",
                )
            }
        } catch (e: Throwable) {
            Log.w(
                "AndroidPreviewCaptureView",
                "client unregister skipped after shutdown: ${e.message}",
            )
        }
        Log.i("AndroidPreviewCaptureView", "Releasing local preview TextureView EGL")
        previewDisplayView.releaseRenderer()
        AndroidRTCViewSupport.releaseRenderer(surfaceViewRenderer, "AndroidPreviewCaptureView")
        Log.i("AndroidPreviewCaptureView", "Released local preview TextureView EGL")
    }

    fun configureRoundedOutline(radiusDp: Float) {
        localOutlineRadiusDp = radiusDp
        previewDisplayView.setLocalPreviewCornerRadiusDp(radiusDp)
        applyLocalPreviewRoundedOutline()
    }

    private fun applyLocalPreviewRoundedOutline() {
        previewDisplayView.setLocalPreviewCornerRadiusDp(localOutlineRadiusDp)
        AndroidRTCViewSupport.applyRoundedOutline(
            view = previewDisplayView,
            radiusDp = localOutlineRadiusDp
        )
        AndroidRTCViewSupport.localPreviewHostOrNull(previewDisplayView)?.let { host ->
            AndroidRTCViewSupport.applyRoundedOutline(view = host, radiusDp = localOutlineRadiusDp)
        }
    }

    private fun bindLocalPreviewCaptureFanout() {
        AndroidRTCViewSupport.addLocalPreviewCaptureSink(previewDisplayView)
        pendingTrack?.let { leftover ->
            AndroidRTCViewSupport.removeTrackSink(leftover, previewDisplayView)
        }
        pendingTrack = null
    }

    fun attach(track: AndroidVideoTrack) {
        // Drop any prior VideoTrack sink so encoder adaptation cannot cap the PiP.
        AndroidRTCViewSupport.removeTrackSink(track, previewDisplayView)
        previewWantsCaptureFanout = true
        pendingTrack = track
        // Register the sink even before TextureView has a surface. Waiting for
        // isReady() left Device3 at LocalPreview 0 fps (`Texture not ready, queued`)
        // while the camera ran at 15. EGL drops until the surface exists.
        bindLocalPreviewCaptureFanout()
        AndroidRTCViewSupport.logD(
            "AndroidPreviewCaptureView",
            "Bound local preview to capturer fanout (not VideoTrack sink)"
        )
    }

    fun detach(track: AndroidVideoTrack) {
        previewWantsCaptureFanout = false
        AndroidRTCViewSupport.removeTrackSink(track, previewDisplayView)
        AndroidRTCViewSupport.removeLocalPreviewCaptureSink(previewDisplayView)
        if (pendingTrack === track) {
            pendingTrack = null
        }
    }

    fun hasActiveSink(): Boolean {
        return previewWantsCaptureFanout &&
            AndroidRTCViewSupport.hasLocalPreviewCaptureSink(previewDisplayView)
    }
}

class AndroidSampleCaptureViewNative(
    private val client: AndroidCallMedia,
) {
    val surfaceViewRenderer: SurfaceViewRenderer =
        AndroidRTCViewSupport.createSurfaceViewRenderer(
            normalizeToUpright = true,
            logTag = "ANDROIDSAMPLECAPTUREVIEW"
        )

    private var pendingTrack: AndroidVideoTrack? = null
    private var attachedTrack: AndroidVideoTrack? = null
    private var rendererHasSink = false
    @Volatile
    private var firstFrameNotePosted = false
    @Volatile
    private var hasRenderedFirstFrameSinceSinkAttach = false
        set(value) {
            field = value
            if (!value) firstFrameNotePosted = false
        }
    private var surfaceReadyRetry: (() -> Unit)? = null
    private var sinkAttachFirstFrameObserver: (() -> Unit)? = null
    private var surfaceCallbackSetup = false
    private var lastAttachedTrackId: String? = null
    private var layoutCallbackSetup = false
    private var lastSurfaceWidth = 0
    private var lastSurfaceHeight = 0
    private var lastRendererWidth = 0
    private var lastRendererHeight = 0
    private var lastReconciledRendererWidth = 0
    private var lastReconciledRendererHeight = 0
    private var lastEglInitSurfaceWidth = 0
    private var lastEglInitSurfaceHeight = 0
    private var rendererGeneration = 0
    private var sinkBoundGeneration = 0
    private var firstFrameHandlerGeneration = 0
    private var rendererParticipantLabel = "unassigned"
    private var everConfirmedFirstFrameTrackId: String? = null
    @Volatile
    private var lastRenderedFrameUptimeMs = 0L
    @Volatile
    private var renderedFramesSinceSinkAttach = 0L
    private var pendingLiveWrapperRebindRequested = false
    private var released = false

    init {
        (surfaceViewRenderer as? CustomSurfaceViewRenderer)?.renderedFrameObserver = {
            lastRenderedFrameUptimeMs = android.os.SystemClock.uptimeMillis()
            renderedFramesSinceSinkAttach += 1
            // First-frame confirm is the event. Do not post every remote
            // frame onto main (Device3 14:43: 30×N Handler messages/s).
            if (!hasRenderedFirstFrameSinceSinkAttach && !firstFrameNotePosted) {
                firstFrameNotePosted = true
                AndroidRTCViewSupport.postToMainThread {
                    noteRenderedFrameOnMainThread()
                }
            }
        }
        registerFirstFrameHandlerForCurrentEglGeneration()
    }

    fun setRendererParticipantLabel(label: String) {
        rendererParticipantLabel = label.trim().ifEmpty { "unassigned" }
    }

    // SurfaceViews composite on their own window layer, so Compose alpha/size/offset modifiers
    // cannot hide them during call-chrome minimize. Park native views off-screen instead of
    // GONE so Surface holders and track sinks stay live (Apple-style browse-while-in-call).
    fun setHidden(hidden: Boolean) {
        if (released) return
        val onMainThread = Looper.myLooper() == Looper.getMainLooper()
        val applyHidden = applyHidden@{
            if (released) return@applyHidden
            AndroidRTCViewSupport.setViewHiddenForCallChromeMinimize(
                view = surfaceViewRenderer,
                hidden = hidden,
                logTag = "AndroidSampleCaptureView"
            )
            AndroidRTCViewSupport.aspectFitContainerOrNull(surfaceViewRenderer)?.let { container ->
                AndroidRTCViewSupport.setViewHiddenForCallChromeMinimize(
                    view = container,
                    hidden = hidden,
                    logTag = "AndroidSampleCaptureView"
                )
            }
            AndroidRTCViewSupport.logD(
                "AndroidSampleCaptureView",
                "[CallChromeMinimize] setHidden hidden=$hidden participant=$rendererParticipantLabel onMainThread=$onMainThread"
            )
        }
        if (onMainThread) {
            applyHidden()
        } else {
            Handler(Looper.getMainLooper()).post { applyHidden() }
        }
    }

    private fun noteRenderedFrameOnMainThread() {
        lastRenderedFrameUptimeMs = android.os.SystemClock.uptimeMillis()
        if (sinkMatchesCurrentRendererGeneration()) {
            renderedFramesSinceSinkAttach += 1
            confirmFirstFrameSinceSinkAttachIfNeeded("sink_frame_delivery")
        }
    }

    private fun confirmFirstFrameSinceSinkAttachIfNeeded(trigger: String) {
        if (hasRenderedFirstFrameSinceSinkAttach) return
        if (!sinkMatchesCurrentRendererGeneration()) return
        hasRenderedFirstFrameSinceSinkAttach = true
        lastAttachedTrackId?.let { everConfirmedFirstFrameTrackId = it }
        AndroidRTCViewSupport.logD(
            "AndroidSampleCaptureView",
            "Confirmed first rendered frame participant=$rendererParticipantLabel trackId=${lastAttachedTrackId ?: "<unknown>"} " +
                "rendererGen=$rendererGeneration handlerGen=$firstFrameHandlerGeneration trigger=$trigger"
        )
        sinkAttachFirstFrameObserver?.invoke()
    }

    private fun notifySinkAttachWaitersOnMainThread() {
        sinkAttachFirstFrameObserver?.invoke()
    }

    fun rendererHasDeliveredFramesSinceCurrentSinkAttach(): Boolean {
        return AndroidRTCViewSupport.runOnMainThreadSync {
            renderedFramesSinceSinkAttach > 0L && sinkMatchesCurrentRendererGeneration()
        }
    }

    fun rendererHadConfirmedFirstFrameSinceSinkAttach(): Boolean {
        return AndroidRTCViewSupport.runOnMainThreadSync {
            hasRenderedFirstFrameSinceSinkAttach && sinkMatchesCurrentRendererGeneration()
        }
    }

    fun rendererEverConfirmedFirstFrameForAttachedTrack(): Boolean {
        return AndroidRTCViewSupport.runOnMainThreadSync {
            rendererEverConfirmedFirstFrameForAttachedTrackOnMainThread()
        }
    }

    fun rendererHasPendingTrackBind(): Boolean {
        return AndroidRTCViewSupport.runOnMainThreadSync { rendererHasPendingTrackBindOnMainThread() }
    }

    fun forceReinitializeRendererForAttachedTrackIfPreFirstFrame(): Boolean {
        return AndroidRTCViewSupport.runOnMainThreadSync {
            val track = attachedTrack ?: pendingTrack ?: return@runOnMainThreadSync false
            if (hasRenderedFirstFrameSinceSinkAttach) return@runOnMainThreadSync false
            if (!isSurfaceReady()) {
                pendingTrack = track
                attachedTrack = track
                rendererHasSink = false
                invokeSurfaceReadyRetry()
                return@runOnMainThreadSync false
            }
            if (!AndroidRTCViewSupport.isLiveVideoTrack(track)) return@runOnMainThreadSync false
            AndroidRTCViewSupport.logD(
                "AndroidSampleCaptureView",
                "Forcing renderer EGL reinit before first frame participant=$rendererParticipantLabel " +
                    "trackId=${lastAttachedTrackId ?: trackIdOrNull(track) ?: "<unknown>"} " +
                    "rendererGen=$rendererGeneration sinkGen=$sinkBoundGeneration"
            )
            pendingTrack = track
            reinitializeRendererSurfaceForLayoutChange()
        }
    }

    fun forceReinitializeRendererForAttachedTrackIfFrameStale(staleThresholdMs: Long = 6_000L): Boolean {
        return AndroidRTCViewSupport.runOnMainThreadSync {
            val track = attachedTrack ?: pendingTrack ?: return@runOnMainThreadSync false
            if (!rendererFramesStaleWhileBoundOnMainThread(staleThresholdMs)) {
                return@runOnMainThreadSync false
            }
            if (!isSurfaceReady()) {
                pendingTrack = track
                attachedTrack = track
                rendererHasSink = false
                invokeSurfaceReadyRetry()
                return@runOnMainThreadSync false
            }
            if (!AndroidRTCViewSupport.isLiveVideoTrack(track)) return@runOnMainThreadSync false
            AndroidRTCViewSupport.logD(
                "AndroidSampleCaptureView",
                "Forcing renderer EGL reinit after stale frames participant=$rendererParticipantLabel " +
                    "trackId=${lastAttachedTrackId ?: trackIdOrNull(track) ?: "<unknown>"} " +
                    "rendererGen=$rendererGeneration sinkGen=$sinkBoundGeneration"
            )
            pendingTrack = track
            reinitializeRendererSurfaceForLayoutChange()
        }
    }

    private fun rendererEverConfirmedFirstFrameForAttachedTrackOnMainThread(): Boolean {
        val trackId = lastAttachedTrackId ?: attachedTrackIdOnMainThread() ?: return false
        return everConfirmedFirstFrameTrackId == trackId
    }

    private fun rendererHasPendingTrackBindOnMainThread(): Boolean {
        if (pendingTrack != null) return true
        if (!isSurfaceReady() && (attachedTrack != null || pendingTrack != null)) return true
        return attachedTrack != null && !rendererHasSink
    }

    fun rendererFramesStaleWhileBound(staleThresholdMs: Long = 6_000L): Boolean {
        return AndroidRTCViewSupport.runOnMainThreadSync {
            rendererFramesStaleWhileBoundOnMainThread(staleThresholdMs)
        }
    }

    private fun rendererFramesStaleWhileBoundOnMainThread(staleThresholdMs: Long): Boolean {
        if (!hasRenderedFirstFrameSinceSinkAttach || !sinkMatchesCurrentRendererGeneration()) {
            return false
        }
        if (lastRenderedFrameUptimeMs <= 0L) return false
        return android.os.SystemClock.uptimeMillis() - lastRenderedFrameUptimeMs >= staleThresholdMs
    }

    private fun rendererHasRecentFramesForCurrentSinkOnMainThread(): Boolean {
        if (!rendererHasSink || !sinkMatchesCurrentRendererGeneration()) return false
        if (!hasRenderedFirstFrameSinceSinkAttach) return false
        if (lastRenderedFrameUptimeMs <= 0L) return false
        return !rendererFramesStaleWhileBoundOnMainThread(6_000L)
    }

    fun setMirror(mirrored: Boolean) {
        surfaceViewRenderer.setMirror(mirrored)
    }

    fun release() {
        val attachedBeforeRelease = attachedTrack
        val pendingBeforeRelease = pendingTrack
        attachedBeforeRelease?.let {
            AndroidRTCViewSupport.removeTrackSink(it, surfaceViewRenderer)
        }
        if (pendingBeforeRelease != null &&
            pendingBeforeRelease !== attachedBeforeRelease
        ) {
            AndroidRTCViewSupport.removeTrackSink(pendingBeforeRelease, surfaceViewRenderer)
        }
        bumpRendererGeneration()
        pendingTrack = null
        attachedTrack = null
        rendererHasSink = false
        hasRenderedFirstFrameSinceSinkAttach = false
        sinkBoundGeneration = 0
        lastAttachedTrackId = null
        everConfirmedFirstFrameTrackId = null
        renderedFramesSinceSinkAttach = 0L
        pendingLiveWrapperRebindRequested = false
        lastReconciledRendererWidth = 0
        lastReconciledRendererHeight = 0
        lastEglInitSurfaceWidth = 0
        lastEglInitSurfaceHeight = 0
        surfaceReadyRetry = null
        sinkAttachFirstFrameObserver = null
        (surfaceViewRenderer as? CustomSurfaceViewRenderer)?.renderedFrameObserver = null
        setHidden(true)
        AndroidRTCViewSupport.aspectFitContainerOrNull(surfaceViewRenderer)?.let { container ->
            AndroidRTCViewSupport.detachFromParent(container)
        }
        AndroidRTCViewSupport.detachFromParent(surfaceViewRenderer)
        released = true
        surfaceRendererInitialized = false
        lastComposeHostWidth = 0
        lastComposeHostHeight = 0
        lastComposeLayoutLock = -1
        queuedAttachTrack = null
        attachPosted = false
        var releaseRendererHere = true
        try {
            releaseRendererHere = client.removeRendererIfTracked(surfaceViewRenderer)
        } catch (e: Throwable) {
            Log.w(
                "AndroidSampleCaptureView",
                "client unregister skipped after shutdown: ${e.message}",
            )
        }
        if (releaseRendererHere) {
            AndroidRTCViewSupport.releaseRenderer(surfaceViewRenderer, "AndroidSampleCaptureView")
        } else {
            AndroidRTCViewSupport.logD(
                "AndroidSampleCaptureView",
                "renderer already released by client reset or never initialized",
            )
        }
    }

    private fun isSurfaceReady(): Boolean =
        AndroidRTCViewSupport.isSurfaceReady(surfaceViewRenderer)

    private fun bumpRendererGeneration() {
        rendererGeneration += 1
        hasRenderedFirstFrameSinceSinkAttach = false
        renderedFramesSinceSinkAttach = 0L
        pendingLiveWrapperRebindRequested = false
    }

    private fun registerFirstFrameHandlerForCurrentEglGeneration() {
        firstFrameHandlerGeneration += 1
        hasRenderedFirstFrameSinceSinkAttach = false
        val handlerGeneration = firstFrameHandlerGeneration
        AndroidRTCViewSupport.registerRendererFirstFrameHandler(
            surfaceViewRenderer,
            handlerGeneration,
        ) { generation ->
            AndroidRTCViewSupport.postToMainThread {
                onEglFirstFrameRenderedOnMainThread(generation)
            }
        }
    }

    private fun ensureFirstFrameHandlerRegistered() {
        if (firstFrameHandlerGeneration == 0) {
            registerFirstFrameHandlerForCurrentEglGeneration()
        }
    }

    private fun onEglFirstFrameRenderedOnMainThread(handlerGeneration: Int) {
        if (handlerGeneration != firstFrameHandlerGeneration) {
            AndroidRTCViewSupport.logD(
                "AndroidSampleCaptureView",
                "Ignored stale EGL first-frame callback participant=$rendererParticipantLabel handlerGen=$handlerGeneration current=$firstFrameHandlerGeneration " +
                    "rendererGen=$rendererGeneration sinkGen=$sinkBoundGeneration trackId=${lastAttachedTrackId ?: "<unknown>"}"
            )
            return
        }
        if (!sinkMatchesCurrentRendererGeneration()) {
            AndroidRTCViewSupport.logD(
                "AndroidSampleCaptureView",
                "Ignored EGL first-frame callback for mismatched sink generation participant=$rendererParticipantLabel " +
                    "rendererGen=$rendererGeneration sinkGen=$sinkBoundGeneration trackId=${lastAttachedTrackId ?: "<unknown>"}"
            )
            return
        }
        confirmFirstFrameSinceSinkAttachIfNeeded("egl_first_frame")
        if (lastRenderedFrameUptimeMs <= 0L) {
            noteRenderedFrameOnMainThread()
        }
    }

    fun setSinkAttachFirstFrameObserver(observer: (() -> Unit)?) {
        AndroidRTCViewSupport.runOnMainThreadSyncUnit {
            sinkAttachFirstFrameObserver = observer
            if (observer == null) return@runOnMainThreadSyncUnit
            if (hasRenderedFirstFrameSinceSinkAttach && sinkMatchesCurrentRendererGeneration()) {
                observer.invoke()
                return@runOnMainThreadSyncUnit
            }
            if (renderedFramesSinceSinkAttach > 0L && sinkMatchesCurrentRendererGeneration()) {
                confirmFirstFrameSinceSinkAttachIfNeeded("sink_attach_observer")
            }
        }
    }

    fun clearSinkAttachFirstFrameObserver() {
        AndroidRTCViewSupport.runOnMainThreadSyncUnit {
            sinkAttachFirstFrameObserver = null
        }
    }

    fun hasPendingLiveWrapperRebind(): Boolean {
        return AndroidRTCViewSupport.runOnMainThreadSync { pendingLiveWrapperRebindRequested }
    }

    fun requestPendingLiveWrapperRebind() {
        AndroidRTCViewSupport.runOnMainThreadSyncUnit { requestPendingLiveWrapperRebindOnMainThread() }
    }

    fun applyPendingLiveWrapperRebindIfEligible(track: AndroidVideoTrack, forceApply: Boolean = false): Boolean {
        return AndroidRTCViewSupport.runOnMainThreadSync {
            applyPendingLiveWrapperRebindOnMainThread(track, forceApply)
        }
    }

    private fun shouldDeferLiveWrapperRebindWhileStaleHasRecentFrames(
        stale: AndroidVideoTrack,
        live: AndroidVideoTrack,
    ): Boolean {
        // Match Swift `shouldDeferLiveWrapperSinkRebindWhileTileDeliversRecentFrames`:
        // never wait for tail frames on a dead Java wrapper (leave / SFU prune).
        // Only skip a same-wrapper live sink that is still painting.
        if (!AndroidRTCViewSupport.isLiveVideoTrack(stale)) return false
        if (!AndroidRTCViewSupport.isLiveVideoTrack(live)) return false
        if (!AndroidRemoteVideoTrackAttachPolicy.tracksShareRendererSinkSource(stale, live)) return false
        return rendererHasRecentFramesForCurrentSinkOnMainThread()
    }

    private fun requestPendingLiveWrapperRebindOnMainThread() {
        pendingLiveWrapperRebindRequested = true
        AndroidRTCViewSupport.logD(
            "AndroidSampleCaptureView",
            "Deferred live wrapper rebind until stale wrapper stops delivering frames " +
                "participant=$rendererParticipantLabel trackId=${lastAttachedTrackId ?: "<unknown>"}"
        )
    }

    private fun applyPendingLiveWrapperRebindOnMainThread(track: AndroidVideoTrack, forceApply: Boolean = false): Boolean {
        if (!pendingLiveWrapperRebindRequested) return false
        if (!forceApply && rendererHasRecentFramesForCurrentSinkOnMainThread()) return false
        if (!AndroidRTCViewSupport.isLiveVideoTrack(track)) {
            Log.w(
                "AndroidSampleCaptureView",
                "Skipped pending live wrapper rebind; resolved receiver is not live " +
                    "participant=$rendererParticipantLabel trackId=${trackIdOrNull(track) ?: "<unknown>"}"
            )
            return false
        }
        pendingLiveWrapperRebindRequested = false
        val stale = attachedTrack
        AndroidRTCViewSupport.logD(
            "AndroidSampleCaptureView",
            "Applying deferred live wrapper rebind after stale wrapper stopped delivering frames " +
                "participant=$rendererParticipantLabel trackId=${trackIdOrNull(track) ?: lastAttachedTrackId ?: "<unknown>"}"
        )
        if (stale != null &&
            !AndroidRTCViewSupport.isLiveVideoTrack(stale) &&
            shouldRebindSameTrackIdStaleWrapper(trackIdOrNull(track), lastAttachedTrackId)
        ) {
            AndroidRTCViewSupport.logD(
                "AndroidSampleCaptureView",
                "Applying deferred live wrapper rebind via EGL reinit " +
                    "participant=$rendererParticipantLabel trackId=${trackIdOrNull(track) ?: lastAttachedTrackId ?: "<unknown>"}"
            )
            AndroidRTCViewSupport.removeTrackSink(stale, surfaceViewRenderer)
            hasRenderedFirstFrameSinceSinkAttach = false
            renderedFramesSinceSinkAttach = 0L
            rendererHasSink = false
            pendingTrack = track
            attachedTrack = track
            notifySinkAttachWaitersOnMainThread()
            if (!isSurfaceReady()) {
                logRendererLayoutState(
                    "attach_queued_surface_not_ready trackId=${trackIdOrNull(track) ?: "<unknown>"}"
                )
                return false
            }
            return reinitializeRendererSurfaceForLayoutChange()
        }
        if (stale != null &&
            AndroidRTCViewSupport.isLiveVideoTrack(stale) &&
            !hasRenderedFirstFrameSinceSinkAttach &&
            shouldRebindSameTrackIdStaleWrapper(trackIdOrNull(track), lastAttachedTrackId)
        ) {
            pendingTrack = track
            attachedTrack = track
            return reinitializeRendererSurfaceForLayoutChange()
        }
        return attachOnMainThread(track)
    }

    private fun rememberSuccessfulSinkAttach(incomingTrackId: String? = null) {
        sinkBoundGeneration = rendererGeneration
        renderedFramesSinceSinkAttach = 0L
        val reboundTrackId = incomingTrackId ?: lastAttachedTrackId
        if (everConfirmedFirstFrameTrackId == null ||
            everConfirmedFirstFrameTrackId != reboundTrackId
        ) {
            hasRenderedFirstFrameSinceSinkAttach = false
            lastRenderedFrameUptimeMs = 0L
        }
    }

    private fun sinkMatchesCurrentRendererGeneration(): Boolean =
        rendererHasSink && sinkBoundGeneration == rendererGeneration

    private fun handleRendererSurfaceDestroyed() {
        logRendererLayoutState("surface_destroyed")
        bumpRendererGeneration()
        rendererHasSink = false
        hasRenderedFirstFrameSinceSinkAttach = false
        lastReconciledRendererWidth = 0
        lastReconciledRendererHeight = 0
        lastSurfaceWidth = 0
        lastSurfaceHeight = 0
        lastEglInitSurfaceWidth = 0
        lastEglInitSurfaceHeight = 0
        attachedTrack?.let { track ->
            if (AndroidRTCViewSupport.isLiveVideoTrack(track)) {
                pendingTrack = track
            }
        }
        invokeSurfaceReadyRetry()
    }

    private fun setupSurfaceCallback() {
        if (surfaceCallbackSetup) return
        ensureFirstFrameHandlerRegistered()
        surfaceCallbackSetup = AndroidRTCViewSupport.installSurfaceReadyCallback(
            surfaceViewRenderer,
            "AndroidSampleCaptureView",
            onReady = { reconcileAttachedSinkAfterSurfaceEvent() },
            onDestroyed = { handleRendererSurfaceDestroyed() },
            onDimensionsChanged = { width, height ->
                if (width <= 0 || height <= 0) return@installSurfaceReadyCallback
                val previousWidth = lastSurfaceWidth
                val previousHeight = lastSurfaceHeight
                val dimensionsChanged = previousWidth != width || previousHeight != height
                lastSurfaceWidth = width
                lastSurfaceHeight = height
                if (AndroidRTCViewSupport.maybeLetterboxConferenceSurface(
                        renderer = surfaceViewRenderer,
                        surfaceWidth = width,
                        surfaceHeight = height,
                    )
                ) {
                    lastEglInitSurfaceWidth = width
                    lastEglInitSurfaceHeight = height
                    logRendererLayoutState(
                        "surface_holder_conference_letterbox",
                        previousWidth,
                        previousHeight,
                    )
                    return@installSurfaceReadyCallback
                }
                if (shouldReinitRendererEglForHolderResize(previousWidth, previousHeight, width, height)) {
                    logRendererLayoutState("surface_holder_resize_reinit", previousWidth, previousHeight)
                    reinitializeRendererSurfaceForLayoutChange()
                    return@installSurfaceReadyCallback
                }
                val tile = conferenceTileHostSize()
                val aspectFitWrap = tile != null &&
                    AndroidRendererLayoutPolicy.isLikelyAspectFitWrapSurfaceMeasure(
                        width,
                        height,
                        tile.first,
                        tile.second,
                    )
                if (aspectFitWrap) {
                    // Letterbox wrap-content is the same SurfaceView. Accept the holder
                    // size so egl_init_stale cannot force a sink teardown.
                    lastEglInitSurfaceWidth = width
                    lastEglInitSurfaceHeight = height
                    logRendererLayoutState("surface_holder_aspect_fit_skip", previousWidth, previousHeight)
                    return@installSurfaceReadyCallback
                }
                if (previousWidth > 0 && previousHeight > 0
                    && previousWidth != width && previousHeight != height
                ) {
                    // Accept the holder size so egl_init_stale cannot force
                    // attach / reconcile to undo this skip in the same frame.
                    lastEglInitSurfaceWidth = width
                    lastEglInitSurfaceHeight = height
                    logRendererLayoutState("surface_holder_rotation_skip", previousWidth, previousHeight)
                    return@installSurfaceReadyCallback
                }
                if (!AndroidRendererLayoutPolicy.shouldReconcileAfterLayoutChange(
                        previousWidth = previousWidth,
                        previousHeight = previousHeight,
                        newWidth = width,
                        newHeight = height,
                        hasPendingTrack = pendingTrack != null,
                        rendererHasSink = rendererHasSink,
                        hasAttachedTrack = attachedTrack != null,
                    )
                ) {
                    return@installSurfaceReadyCallback
                }
                reconcileAttachedSinkAfterSurfaceEvent(
                    forceReattach = dimensionsChanged && pendingTrack != null,
                )
            }
        )
        if (surfaceCallbackSetup && isSurfaceReady()) {
            AndroidRTCViewSupport.postToMainThread { reconcileAttachedSinkAfterSurfaceEvent() }
        }
        setupLayoutCallback()
    }

    private fun setupLayoutCallback() {
        if (layoutCallbackSetup) return
        layoutCallbackSetup = true
        // Never EGL-reinit inside OnLayout / PerformTraversals. Same-size is a no-op (lesson 30).
        surfaceViewRenderer.addOnLayoutChangeListener { _, left, top, right, bottom, oldLeft, oldTop, oldRight, oldBottom ->
            val width = right - left
            val height = bottom - top
            val oldWidth = oldRight - oldLeft
            val oldHeight = oldBottom - oldTop
            if (width <= 0 || height <= 0) return@addOnLayoutChangeListener
            if (width == oldWidth && height == oldHeight && !rendererEglNeedsSurfaceResync()) {
                return@addOnLayoutChangeListener
            }
            if (layoutReconcilePosted) return@addOnLayoutChangeListener
            layoutReconcilePosted = true
            composeLayoutHandler.post {
                layoutReconcilePosted = false
                reconcileAfterRendererLayout(width, height)
            }
        }
    }

    private fun refreshSurfaceCallbacksAfterRendererReset() {
        surfaceCallbackSetup = false
        setupSurfaceCallback()
    }

    private fun surfaceLayoutIsDrifted(): Boolean {
        val viewWidth = surfaceViewRenderer.width
        val viewHeight = surfaceViewRenderer.height
        if (viewWidth <= 0 || viewHeight <= 0) return false
        if (lastSurfaceWidth > 0 && lastSurfaceHeight > 0 &&
            (viewWidth != lastSurfaceWidth || viewHeight != lastSurfaceHeight)
        ) {
            return true
        }
        return false
    }

    private fun eglInitMatchesCurrentSurface(): Boolean {
        if (lastSurfaceWidth <= 0 || lastSurfaceHeight <= 0) return false
        if (lastEglInitSurfaceWidth <= 0 || lastEglInitSurfaceHeight <= 0) return false
        return lastEglInitSurfaceWidth == lastSurfaceWidth &&
            lastEglInitSurfaceHeight == lastSurfaceHeight
    }

    private fun refreshCurrentSurfaceDimensionsIfAvailable() {
        val dimensions = AndroidRTCViewSupport.currentSurfaceDimensions(surfaceViewRenderer) ?: return
        if (dimensions.first <= 0 || dimensions.second <= 0) return
        lastSurfaceWidth = dimensions.first
        lastSurfaceHeight = dimensions.second
    }

    private fun isLikelyTransientFullscreenSurfaceMeasure(
        surfaceWidth: Int,
        surfaceHeight: Int,
    ): Boolean {
        val viewWidth = surfaceViewRenderer.width
        val viewHeight = surfaceViewRenderer.height
        if (viewWidth <= 0 || viewHeight <= 0 || surfaceWidth <= 0 || surfaceHeight <= 0) {
            return false
        }
        val viewArea = viewWidth.toLong() * viewHeight.toLong()
        val surfaceArea = surfaceWidth.toLong() * surfaceHeight.toLong()
        // Compose may briefly report a fullscreen holder size before tile constraints apply.
        return surfaceArea > (viewArea * 3L) / 2L
    }

    private fun hasActiveSinkFailureReasonOnMainThread(): String {
        if (!sinkMatchesCurrentRendererGeneration()) {
            return "sink_generation_mismatch(rendererGen=$rendererGeneration sinkGen=$sinkBoundGeneration)"
        }
        if (!isSurfaceReady()) return "surface_not_ready"
        if (!eglInitMatchesCurrentSurface()) {
            return "egl_init_stale(egl=${lastEglInitSurfaceWidth}x${lastEglInitSurfaceHeight} " +
                "surface=${lastSurfaceWidth}x${lastSurfaceHeight})"
        }
        val track = attachedTrack ?: return "no_attached_track"
        if (!AndroidRTCViewSupport.isLiveVideoTrack(track)) {
            if (rendererHasRecentFramesForCurrentSinkOnMainThread()) {
                return "attached_track_not_live_recent_frames"
            }
            return "attached_track_not_live"
        }
        return "ok"
    }

    private fun rendererAttachDiagnosticSummaryOnMainThread(): String {
        val viewWidth = surfaceViewRenderer.width
        val viewHeight = surfaceViewRenderer.height
        val now = android.os.SystemClock.uptimeMillis()
        val lastFrameAgeMs = if (lastRenderedFrameUptimeMs > 0L) {
            now - lastRenderedFrameUptimeMs
        } else {
            -1L
        }
        val attached = attachedTrack
        val pending = pendingTrack
        val attachedLive = attached?.let { AndroidRTCViewSupport.isLiveVideoTrack(it) } ?: false
        val pendingLive = pending?.let { AndroidRTCViewSupport.isLiveVideoTrack(it) } ?: false
        return "participant=$rendererParticipantLabel " +
            "surface=${lastSurfaceWidth}x${lastSurfaceHeight} " +
            "view=${viewWidth}x${viewHeight} " +
            "eglInit=${lastEglInitSurfaceWidth}x${lastEglInitSurfaceHeight} " +
            "renderer=${lastRendererWidth}x${lastRendererHeight} " +
            "surfaceReady=${isSurfaceReady()} " +
            "rendererHasSink=$rendererHasSink " +
            "hasActiveSink=${hasActiveSinkOnMainThread()} " +
            "hasActiveSinkReason=${hasActiveSinkFailureReasonOnMainThread()} " +
            "eglNeedsResync=${rendererEglNeedsSurfaceResync()} " +
            "transientFullscreen=${isLikelyTransientFullscreenSurfaceMeasure(lastSurfaceWidth, lastSurfaceHeight)} " +
            "pendingTrack=${pendingTrack != null} " +
            "attachedLive=$attachedLive pendingLive=$pendingLive " +
            "trackId=${lastAttachedTrackId ?: "<none>"} " +
            "rendererGen=$rendererGeneration sinkGen=$sinkBoundGeneration " +
            "firstFrame=$hasRenderedFirstFrameSinceSinkAttach " +
            "framesSinceAttach=$renderedFramesSinceSinkAttach lastFrameAgeMs=$lastFrameAgeMs"
    }

    private fun logRendererLayoutState(reason: String, previousWidth: Int = 0, previousHeight: Int = 0) {
        if (!AndroidRTCViewSupport.rendererLayoutDiagnosticsEnabled()) return
        val transition = if (previousWidth > 0 || previousHeight > 0) {
            " transition=${previousWidth}x${previousHeight}->${lastSurfaceWidth}x${lastSurfaceHeight}"
        } else {
            ""
        }
        AndroidRTCViewSupport.logD(
            "AndroidSampleCaptureView",
            "Renderer layout [$reason]$transition ${rendererAttachDiagnosticSummaryOnMainThread()}"
        )
    }

    fun rendererAttachDiagnosticSummary(): String {
        if (!AndroidRTCViewSupport.rendererLayoutDiagnosticsEnabled()) {
            return "participant=$rendererParticipantLabel diagnostics=release"
        }
        return AndroidRTCViewSupport.runOnMainThreadSyncStringNullable {
            rendererAttachDiagnosticSummaryOnMainThread()
        } ?: "participant=$rendererParticipantLabel diagnostics_unavailable"
    }

    private fun conferenceTileHostSize(): Pair<Int, Int>? {
        val host = AndroidRTCViewSupport.aspectFitContainerOrNull(surfaceViewRenderer)
        val width = host?.width ?: 0
        val height = host?.height ?: 0
        if (width <= 0 || height <= 0) return null
        return Pair(width, height)
    }

    private fun shouldReinitRendererEglForHolderResize(
        previousWidth: Int,
        previousHeight: Int,
        newWidth: Int,
        newHeight: Int,
    ): Boolean {
        if (newWidth <= 0 || newHeight <= 0) return false
        if (isLikelyTransientFullscreenSurfaceMeasure(newWidth, newHeight)) return false
        val tile = conferenceTileHostSize()
        if (!AndroidRendererLayoutPolicy.shouldReinitRendererEglForImmediateHolderResize(
                previousWidth = previousWidth,
                previousHeight = previousHeight,
                newWidth = newWidth,
                newHeight = newHeight,
                windowOrientationMatchesConfiguration = AndroidRTCViewSupport
                    .windowOrientationMatchesConfiguration(surfaceViewRenderer),
                tileWidth = tile?.first ?: 0,
                tileHeight = tile?.second ?: 0,
            )
        ) {
            return false
        }
        // Compose reports a fullscreen holder blip before tile constraints settle.
        if (isLikelyTransientFullscreenSurfaceMeasure(previousWidth, previousHeight)) return true
        return rendererEglNeedsSurfaceResync()
    }

    private fun rendererEglNeedsSurfaceResync(): Boolean {
        if (!isSurfaceReady()) return false
        refreshCurrentSurfaceDimensionsIfAvailable()
        if (lastSurfaceWidth <= 0 || lastSurfaceHeight <= 0) return false
        if (isLikelyTransientFullscreenSurfaceMeasure(lastSurfaceWidth, lastSurfaceHeight)) {
            return false
        }
        if (lastEglInitSurfaceWidth <= 0 || lastEglInitSurfaceHeight <= 0) {
            // EGL was initialized during Compose setup but we never recorded the holder size.
            return true
        }
        return !eglInitMatchesCurrentSurface()
    }

    private fun shouldAllowImmediateEglReinitForCurrentLayout(): Boolean {
        val width = surfaceViewRenderer.width
        val height = surfaceViewRenderer.height
        if (width <= 0 || height <= 0) return false
        val tile = conferenceTileHostSize()
        val previousWidth = if (lastEglInitSurfaceWidth > 0) lastEglInitSurfaceWidth else lastRendererWidth
        val previousHeight = if (lastEglInitSurfaceHeight > 0) lastEglInitSurfaceHeight else lastRendererHeight
        return AndroidRendererLayoutPolicy.shouldAllowAttachDrivenEglReinit(
            previousWidth = previousWidth,
            previousHeight = previousHeight,
            newWidth = width,
            newHeight = height,
            eglNeedsResync = rendererEglNeedsSurfaceResync(),
            windowOrientationMatchesConfiguration = AndroidRTCViewSupport
                .windowOrientationMatchesConfiguration(surfaceViewRenderer),
            tileWidth = tile?.first ?: 0,
            tileHeight = tile?.second ?: 0,
            lastRendererWidth = lastRendererWidth,
            lastRendererHeight = lastRendererHeight,
        )
    }

    private fun shouldReinitializeRendererEglForLayout(): Boolean {
        return shouldAllowImmediateEglReinitForCurrentLayout()
    }

    private fun requiresRendererEglReinitForLayout(
        previousWidth: Int,
        previousHeight: Int,
        width: Int,
        height: Int,
    ): Boolean {
        return shouldReinitRendererEglForHolderResize(previousWidth, previousHeight, width, height) &&
            (attachedTrack != null || pendingTrack != null)
    }

    /// After Compose has laid out the new orientation, one EGL reinit is allowed.
    private fun requiresRendererEglReinitAfterComposeLayout(
        width: Int,
        height: Int,
    ): Boolean {
        if (attachedTrack == null && pendingTrack == null) return false
        if (isLikelyTransientFullscreenSurfaceMeasure(width, height)) return false
        val tile = conferenceTileHostSize()
        if (tile != null &&
            AndroidRendererLayoutPolicy.isLikelyAspectFitWrapSurfaceMeasure(
                width,
                height,
                tile.first,
                tile.second,
            )
        ) {
            return false
        }
        return AndroidRendererLayoutPolicy.shouldReinitRendererEglAfterComposeLayoutSettled(
            viewWidth = width,
            viewHeight = height,
            lastRendererWidth = lastRendererWidth,
            lastRendererHeight = lastRendererHeight,
            eglNeedsResync = rendererEglNeedsSurfaceResync(),
            windowOrientationMatchesConfiguration = AndroidRTCViewSupport
                .windowOrientationMatchesConfiguration(surfaceViewRenderer),
        )
    }

    private fun layoutResizeRequiresRendererReinit(
        previousWidth: Int,
        previousHeight: Int,
        newWidth: Int,
        newHeight: Int,
    ): Boolean {
        return shouldReinitRendererEglForHolderResize(previousWidth, previousHeight, newWidth, newHeight)
    }

    private fun sinkRebindRequiresEglReinit(reason: String): Boolean {
        rendererEglNeedsSurfaceResync()
        if (shouldReinitializeRendererEglForLayout()) return true
        // SFU renegotiation rotates the Java track wrapper; sink-only swaps leave EGL bound to
        // a dead native receiver and the tile freezes after the next wrapper rotation.
        if (reason == "SFU track wrapper refresh" ||
            reason == "stale wrapper surface reconcile" ||
            reason == "pending live wrapper reconcile"
        ) {
            return true
        }
        if (!hasRenderedFirstFrameSinceSinkAttach) {
            // Do not reinit at 0×0 (Device3 22:43:57). Surface created attaches.
            return false
        }
        return false
    }

    private fun reinitializeRendererSurfaceForLayoutChange(): Boolean {
        if (!isSurfaceReady()
            && !AndroidRendererLayoutPolicy.shouldAllowEglReinitWhileSurfaceNotReady()
        ) {
            logRendererLayoutState("egl_reinit_skipped_surface_not_ready")
            return false
        }
        bumpRendererGeneration()
        registerFirstFrameHandlerForCurrentEglGeneration()
        val track = pendingTrack ?: attachedTrack
        if (track == null) {
            // Unassigned pool slots must not steal the shared EGL context from local
            // preview / live remotes. Remember the new size; attach initializes EGL.
            lastRendererWidth = surfaceViewRenderer.width
            lastRendererHeight = surfaceViewRenderer.height
            logRendererLayoutState("egl_reinit_idle_pool_slot_skipped")
            return true
        }
        if (!AndroidRTCViewSupport.isLiveVideoTrack(track)) {
            attachedTrack?.let { AndroidRTCViewSupport.removeTrackSink(it, surfaceViewRenderer) }
            attachedTrack = null
            pendingTrack = null
            rendererHasSink = false
            invokeSurfaceReadyRetry()
            return false
        }
        attachedTrack?.let { AndroidRTCViewSupport.removeTrackSink(it, surfaceViewRenderer) }
        rendererHasSink = false
        lastReconciledRendererWidth = 0
        lastReconciledRendererHeight = 0
        logRendererLayoutState(
            "egl_reinit_with_track trackId=${lastAttachedTrackId ?: trackIdOrNull(track) ?: "<unknown>"}"
        )
        if (!client.reinitializeSurfaceRenderer(surfaceViewRenderer, mirror = false)) {
            pendingTrack = track
            attachedTrack = track
            invokeSurfaceReadyRetry()
            return false
        }
        refreshSurfaceCallbacksAfterRendererReset()
        if (!isSurfaceReady()) {
            pendingTrack = track
            attachedTrack = track
            invokeSurfaceReadyRetry()
            return false
        }
        if (AndroidRTCViewSupport.addTrackSink(
                track,
                surfaceViewRenderer,
                "AndroidSampleCaptureView",
                "Reattached track after renderer surface reinit"
            )
        ) {
            attachedTrack = track
            rememberAttachedTrackId(track)
            rendererHasSink = true
            rememberSuccessfulSinkAttach(trackIdOrNull(track))
            pendingTrack = null
            surfaceReadyRetry = null
            rememberReconciledRendererDimensions()
            rememberEglInitSurfaceDimensions()
            lastRendererWidth = surfaceViewRenderer.width
            lastRendererHeight = surfaceViewRenderer.height
            pendingLiveWrapperRebindRequested = false
            logRendererLayoutState("egl_reinit_with_track_complete")
            return true
        }
        pendingTrack = track
        attachedTrack = track
        rendererHasSink = false
        logRendererLayoutState("egl_reinit_with_track_failed")
        invokeSurfaceReadyRetry()
        return false
    }

    private fun rebindRendererSinkForTrackRefresh(
        previousTrack: AndroidVideoTrack,
        track: AndroidVideoTrack,
        reason: String,
    ): Boolean {
        pendingTrack = track
        if (!AndroidRTCViewSupport.isLiveVideoTrack(track)) {
            Log.w(
                "AndroidSampleCaptureView",
                "Aborted sink rebind with non-live incoming track participant=$rendererParticipantLabel " +
                    "trackId=${lastAttachedTrackId ?: trackIdOrNull(track) ?: "<unknown>"} reason=$reason"
            )
            if (AndroidRTCViewSupport.isLiveVideoTrack(previousTrack) &&
                rendererHasSink &&
                sinkMatchesCurrentRendererGeneration()
            ) {
                pendingTrack = previousTrack
                attachedTrack = previousTrack
                return true
            }
            attachedTrack = null
            rendererHasSink = false
            invokeSurfaceReadyRetry()
            return false
        }
        if (!AndroidRTCViewSupport.isLiveVideoTrack(previousTrack)) {
            AndroidRTCViewSupport.logD(
                "AndroidSampleCaptureView",
                "Rebinding renderer sink after dead wrapper refresh requires renderer surface reinit " +
                    "participant=$rendererParticipantLabel trackId=${lastAttachedTrackId ?: trackIdOrNull(track) ?: "<unknown>"} " +
                    "reason=$reason rendererGen=$rendererGeneration sinkGen=$sinkBoundGeneration"
            )
            AndroidRTCViewSupport.removeTrackSink(previousTrack, surfaceViewRenderer)
            attachedTrack = null
            rendererHasSink = false
            pendingTrack = track
            return reinitializeRendererSurfaceForLayoutChange()
        }
        if (!isSurfaceReady()) {
            AndroidRTCViewSupport.removeTrackSink(previousTrack, surfaceViewRenderer)
            attachedTrack = track
            rendererHasSink = false
            invokeSurfaceReadyRetry()
            return false
        }
        if (sinkRebindRequiresEglReinit(reason)) {
            AndroidRTCViewSupport.logD(
                "AndroidSampleCaptureView",
                "Rebinding renderer sink after $reason requires renderer surface reinit " +
                    "participant=$rendererParticipantLabel trackId=${lastAttachedTrackId ?: trackIdOrNull(track) ?: "<unknown>"} " +
                    "rendererGen=$rendererGeneration sinkGen=$sinkBoundGeneration " +
                    "firstFrame=$hasRenderedFirstFrameSinceSinkAttach " +
                    "prevPlatform=${previousTrack.hashCode()} " +
                    "nextPlatform=${track.hashCode()}"
            )
            pendingTrack = track
            return reinitializeRendererSurfaceForLayoutChange()
        }

        AndroidRTCViewSupport.logD(
            "AndroidSampleCaptureView",
            "Rebinding renderer sink after $reason with sink-only swap " +
                "participant=$rendererParticipantLabel trackId=${lastAttachedTrackId ?: trackIdOrNull(track) ?: "<unknown>"} " +
                "rendererGen=$rendererGeneration sinkGen=$sinkBoundGeneration " +
                "firstFrame=$hasRenderedFirstFrameSinceSinkAttach"
        )

        AndroidRTCViewSupport.removeTrackSink(previousTrack, surfaceViewRenderer)
        if (AndroidRTCViewSupport.addTrackSink(
                track,
                surfaceViewRenderer,
                "AndroidSampleCaptureView",
                "Rebound renderer sink after $reason"
            )
        ) {
            attachedTrack = track
            rememberAttachedTrackId(track)
            rendererHasSink = true
            rememberSuccessfulSinkAttach(trackIdOrNull(track))
            pendingTrack = null
            surfaceReadyRetry = null
            rememberReconciledRendererDimensions()
            lastRendererWidth = surfaceViewRenderer.width
            lastRendererHeight = surfaceViewRenderer.height
            return true
        }

        rendererHasSink = false
        pendingTrack = track
        invokeSurfaceReadyRetry()
        return false
    }

    private fun rememberEglInitSurfaceDimensions() {
        if (lastSurfaceWidth <= 0 || lastSurfaceHeight <= 0) {
            refreshCurrentSurfaceDimensionsIfAvailable()
        }
        if (lastSurfaceWidth <= 0 || lastSurfaceHeight <= 0) return
        lastEglInitSurfaceWidth = lastSurfaceWidth
        lastEglInitSurfaceHeight = lastSurfaceHeight
    }

    private fun reconcileAfterRendererLayout(width: Int, height: Int) {
        if (width <= 0 || height <= 0) return
        val previousWidth = lastRendererWidth
        val previousHeight = lastRendererHeight
        val dimensionsChanged = previousWidth != width || previousHeight != height
        if (requiresRendererEglReinitForLayout(previousWidth, previousHeight, width, height)) {
            lastRendererWidth = width
            lastRendererHeight = height
            reinitializeRendererSurfaceForLayoutChange()
            return
        }
        if (!AndroidRendererLayoutPolicy.shouldReconcileAfterLayoutChange(
                previousWidth = previousWidth,
                previousHeight = previousHeight,
                newWidth = width,
                newHeight = height,
                hasPendingTrack = pendingTrack != null,
                rendererHasSink = rendererHasSink,
                hasAttachedTrack = attachedTrack != null,
            )
        ) {
            return
        }
        lastRendererWidth = width
        lastRendererHeight = height
        val bothAxesChanged = previousWidth > 0 && previousHeight > 0
            && previousWidth != width && previousHeight != height
        if (bothAxesChanged) {
            return
        }
        reconcileAttachedSinkAfterSurfaceEvent(forceReattach = dimensionsChanged)
    }

    fun detachCurrentTrack() {
        attachedTrack?.let { AndroidRTCViewSupport.removeTrackSink(it, surfaceViewRenderer) }
        attachedTrack = null
        pendingTrack = null
        rendererHasSink = false
        hasRenderedFirstFrameSinceSinkAttach = false
        sinkBoundGeneration = 0
        lastAttachedTrackId = null
        lastReconciledRendererWidth = 0
        lastReconciledRendererHeight = 0
        lastEglInitSurfaceWidth = 0
        lastEglInitSurfaceHeight = 0
    }

    private fun reconcileAttachedSinkAfterSurfaceEvent(forceReattach: Boolean = false) {
        val track = pendingTrack ?: attachedTrack ?: run {
            invokeSurfaceReadyRetry()
            return
        }
        if (!AndroidRTCViewSupport.isLiveVideoTrack(track)) {
            AndroidRTCViewSupport.removeTrackSink(track, surfaceViewRenderer)
            attachedTrack = null
            pendingTrack = null
            rendererHasSink = false
            hasRenderedFirstFrameSinceSinkAttach = false
            invokeSurfaceReadyRetry()
            return
        }
        if (!isSurfaceReady()) {
            pendingTrack = track
            rendererHasSink = false
            invokeSurfaceReadyRetry()
            return
        }
        val attached = attachedTrack
        if (attached != null &&
            !AndroidRTCViewSupport.isLiveVideoTrack(attached) &&
            AndroidRTCViewSupport.isLiveVideoTrack(track) &&
            !AndroidRemoteVideoTrackAttachPolicy.tracksShareRendererSinkSource(attached, track)
        ) {
            rebindRendererSinkForTrackRefresh(
                attached,
                track,
                "stale wrapper surface reconcile"
            )
            return
        }
        if (shouldAllowImmediateEglReinitForCurrentLayout()) {
            reinitializeRendererSurfaceForLayoutChange()
            return
        }
        val pending = pendingTrack
        if (pending != null &&
            attached != null &&
            AndroidRTCViewSupport.isLiveVideoTrack(pending) &&
            !AndroidRemoteVideoTrackAttachPolicy.tracksShareRendererSinkSource(attached, pending)
        ) {
            rebindRendererSinkForTrackRefresh(
                attached,
                pending,
                "pending live wrapper reconcile"
            )
            return
        }
        if (rendererHasSink && pendingTrack == null && !forceReattach && isSurfaceReady()) {
            val liveAttached = attachedTrack
            if (liveAttached != null &&
                AndroidRTCViewSupport.isLiveVideoTrack(liveAttached) &&
                !rendererEglNeedsSurfaceResync() &&
                !shouldReinitializeRendererEglForLayout()
            ) {
                return
            }
        }
        if (forceReattach && shouldReinitializeRendererEglForLayout()) {
            reinitializeRendererSurfaceForLayoutChange()
            return
        }
        rendererHasSink = false
        AndroidRTCViewSupport.removeTrackSink(track, surfaceViewRenderer)
        if (AndroidRTCViewSupport.addTrackSink(
                track,
                surfaceViewRenderer,
                "AndroidSampleCaptureView",
                "Reattached track after surface event"
            )
        ) {
            attachedTrack = track
            rememberAttachedTrackId(track)
            rendererHasSink = true
            rememberSuccessfulSinkAttach(trackIdOrNull(track))
            rememberReconciledRendererDimensions()
            rememberEglInitSurfaceDimensions()
            pendingTrack = null
            surfaceReadyRetry = null
        } else {
            pendingTrack = null
            if (attachedTrack === track) {
                attachedTrack = null
            }
            rendererHasSink = false
            hasRenderedFirstFrameSinceSinkAttach = false
            invokeSurfaceReadyRetry()
        }
    }

    fun setSurfaceReadyRetry(retry: () -> Unit) {
        surfaceReadyRetry = retry
        if (pendingTrack != null && isSurfaceReady()) {
            reconcileAttachedSinkAfterSurfaceEvent()
        }
    }

    fun rendererDidInitialize() {
        AndroidRTCViewSupport.runOnMainThreadSyncUnit { rendererDidInitializeOnMainThread() }
    }

    /// 2-up → 1:1: drop the 317×564 letterbox and fill the Compose tile.
    /// Do not remount the leftover AndroidView (`composeTileKey` is stable);
    /// this flips native scale state on the reused renderer.
    fun applySoloFullscreenLayout() {
        if (released) return
        AndroidRTCViewSupport.runOnMainThreadSyncUnit {
            AndroidRTCViewSupport.setRemoteCameraLayoutLock(
                renderer = surfaceViewRenderer,
                conference = false,
            )
            AndroidRTCViewSupport.clearRemoteCameraScaleLayoutCache(surfaceViewRenderer)
            AndroidRTCViewSupport.remoteCameraHostContainer(
                renderer = surfaceViewRenderer,
                prefersAspectFit = false,
                cornerRadiusDp = 0f,
                fillWhenOrientationMatches = true,
            )
            surfaceViewRenderer.requestLayout()
            (surfaceViewRenderer.parent as? View)?.requestLayout()
        }
    }

    /// 1:1 → 2-up: letterbox the leftover remote in the settled 16:9 cell.
    /// Do not SCALE_ASPECT_FILL the first remote at 1002×564 (Device3 08:17:50).
    fun applyConferenceGridLayout() {
        if (released) return
        AndroidRTCViewSupport.runOnMainThreadSyncUnit {
            val host = AndroidRTCViewSupport.aspectFitContainerOrNull(surfaceViewRenderer)
            val tileW = host?.width ?: 0
            val tileH = host?.height ?: 0
            if (AndroidRTCViewSupport.applyConferenceLetterboxForComposeTile(
                    renderer = surfaceViewRenderer,
                    tileWidthPx = tileW,
                    tileHeightPx = tileH,
                )
            ) {
                return@runOnMainThreadSyncUnit
            }
            val remembered = AndroidRTCViewSupport.rememberedSettledConferenceTileSize()
            val (windowW, windowH) = AndroidRTCViewSupport.windowSizeForView(surfaceViewRenderer)
            if (remembered != null
                && AndroidRendererLayoutPolicy.shouldUseRememberedSettledConferenceTile(
                    hostWidth = tileW,
                    hostHeight = tileH,
                    rememberedWidth = remembered.first,
                    rememberedHeight = remembered.second,
                    windowWidth = windowW,
                    windowHeight = windowH,
                )
                && AndroidRTCViewSupport.applyConferenceLetterboxForComposeTile(
                    renderer = surfaceViewRenderer,
                    tileWidthPx = remembered.first,
                    tileHeightPx = remembered.second,
                )
            ) {
                return@runOnMainThreadSyncUnit
            }
            AndroidRTCViewSupport.setRemoteCameraLayoutLock(
                renderer = surfaceViewRenderer,
                conference = true,
            )
            if (AndroidRTCViewSupport.shouldKeepExistingConferenceLetterbox(
                    renderer = surfaceViewRenderer,
                    hostWidth = tileW,
                    hostHeight = tileH,
                )
            ) {
                return@runOnMainThreadSyncUnit
            }
            val radius = AndroidRTCViewSupport.remoteCameraCornerRadiusDp(surfaceViewRenderer)
            AndroidRTCViewSupport.clearRemoteCameraScaleLayoutCache(surfaceViewRenderer)
            AndroidRTCViewSupport.remoteCameraHostContainer(
                renderer = surfaceViewRenderer,
                prefersAspectFit = true,
                cornerRadiusDp = radius,
                fillWhenOrientationMatches = false,
            )
            surfaceViewRenderer.requestLayout()
            (surfaceViewRenderer.parent as? View)?.requestLayout()
        }
    }

    /// 1:1 → 2-up leftover: 16:9 tile px is the viewport. A later apply that
    /// still reads leftover 1:1 host width must not MATCH_PARENT-FILL.
    fun applyConferenceLetterboxForComposeTile(tileWidthPx: Int, tileHeightPx: Int): Boolean {
        if (released) return false
        var applied = false
        AndroidRTCViewSupport.runOnMainThreadSyncUnit {
            applied = AndroidRTCViewSupport.applyConferenceLetterboxForComposeTile(
                renderer = surfaceViewRenderer,
                tileWidthPx = tileWidthPx,
                tileHeightPx = tileHeightPx,
            )
        }
        return applied
    }

    private fun rendererDidInitializeOnMainThread() {
        ensureFirstFrameHandlerRegistered()
        lastRendererWidth = surfaceViewRenderer.width
        lastRendererHeight = surfaceViewRenderer.height
        if (!surfaceCallbackSetup) {
            setupSurfaceCallback()
        }
        if (pendingTrack == null &&
            attachedTrack != null &&
            rendererHasSink &&
            sinkMatchesCurrentRendererGeneration() &&
            isSurfaceReady() &&
            !rendererEglNeedsSurfaceResync()
        ) {
            logRendererLayoutState("renderer_did_initialize_reuse")
            return
        }
        lastEglInitSurfaceWidth = 0
        lastEglInitSurfaceHeight = 0
        hasRenderedFirstFrameSinceSinkAttach = false
        logRendererLayoutState("renderer_did_initialize")
        val track = attachedTrack ?: pendingTrack ?: return
        pendingTrack = track
        attachedTrack = track
        if (isSurfaceReady()) {
            reconcileAttachedSinkAfterSurfaceEvent(forceReattach = true)
        } else {
            invokeSurfaceReadyRetry()
        }
    }

    private val composeLayoutHandler = Handler(Looper.getMainLooper())
    private var composeLayoutUpdatePosted = false
    private var layoutReconcilePosted = false
    @Volatile
    private var attachPosted = false
    @Volatile
    private var queuedAttachTrack: AndroidVideoTrack? = null
    @Volatile
    private var surfaceRendererInitialized = false
    private var lastComposeHostWidth = 0
    private var lastComposeHostHeight = 0
    private var lastComposeLayoutLock = -1

    fun rendererDidUpdateLayout() {
        AndroidRTCViewSupport.runOnMainThreadSyncUnit { rendererDidUpdateLayoutOnMainThread() }
    }

    /// Compose `AndroidView.update` runs on the main thread during layout; defer EGL reconcile so
    /// a multiparty grid cannot synchronously reinit every tile in one frame and trigger ANR.
    /// Skip when the renderer size is unchanged. Missing sink is an attach event, not a layout event.
    /// Treating `!rendererHasSink` as dirty re-entered update → controller Task → reattach → update
    /// (Device3 10:43 ANR, 4M GC, 0 fps, no receiver cryptors).
    fun rendererDidUpdateLayoutFromCompose(): Boolean {
        if (composeLayoutUpdatePosted) return false
        val width = surfaceViewRenderer.width
        val height = surfaceViewRenderer.height
        if (width <= 0 || height <= 0) return false
        if (width == lastRendererWidth &&
            height == lastRendererHeight &&
            !rendererEglNeedsSurfaceResync()
        ) {
            return false
        }
        composeLayoutUpdatePosted = true
        composeLayoutHandler.post {
            composeLayoutUpdatePosted = false
            rendererDidUpdateLayoutOnMainThread()
        }
        return true
    }

    private fun rendererDidUpdateLayoutOnMainThread() {
        val width = surfaceViewRenderer.width
        val height = surfaceViewRenderer.height
        if (requiresRendererEglReinitAfterComposeLayout(width, height)) {
            lastRendererWidth = width
            lastRendererHeight = height
            reinitializeRendererSurfaceForLayoutChange()
            return
        }
        reconcileAfterRendererLayout(width, height)
    }

    fun rendererLayoutNeedsSinkReconcile(): Boolean {
        return AndroidRTCViewSupport.runOnMainThreadSync { rendererLayoutNeedsSinkReconcileOnMainThread() }
    }

    private fun rendererLayoutNeedsSinkReconcileOnMainThread(): Boolean {
        val hasTrack = attachedTrack != null || pendingTrack != null
        if (!hasTrack) return false
        if (pendingTrack != null) return true
        if (!isSurfaceReady()) return true
        if (rendererEglNeedsSurfaceResync()) return true
        val attached = attachedTrack
        val pending = pendingTrack
        if (attached != null &&
            pending != null &&
            AndroidRTCViewSupport.isLiveVideoTrack(pending) &&
            !AndroidRemoteVideoTrackAttachPolicy.tracksShareRendererSinkSource(attached, pending)
        ) {
            return true
        }
        if (rendererHasSink && sinkBoundGeneration != rendererGeneration) return true
        if (rendererHasSink && !hasRenderedFirstFrameSinceSinkAttach) {
            // Pre-first-frame bind is normal after attach; only reconcile when surface/EGL drift.
            return rendererEglNeedsSurfaceResync() || pendingTrack != null
        }
        if (!rendererHasSink) return false
        return shouldReinitializeRendererEglForLayout()
    }

    fun attachedTrackIsLive(): Boolean {
        return AndroidRTCViewSupport.runOnMainThreadSync { attachedTrackIsLiveOnMainThread() }
    }

    private fun attachedTrackIsLiveOnMainThread(): Boolean {
        val attached = attachedTrack ?: return false
        return AndroidRTCViewSupport.isLiveVideoTrack(attached)
    }

    fun participantRendererAttachProbeFlags(track: AndroidVideoTrack): Int {
        return AndroidRTCViewSupport.runOnMainThreadSyncInt {
            reconcileStaleFirstFrameFlagForAttachedTrackOnMainThread()
            var flags = 0
            if (hasActiveSinkOnMainThread()) {
                flags = flags or 1
            }
            if (attachedTrackSharesRendererSinkOnMainThread(track)) {
                flags = flags or 2
            }
            if (rendererLayoutNeedsSinkReconcileOnMainThread()) {
                flags = flags or 4
            }
            if (attachedTrackIsLiveOnMainThread()) {
                flags = flags or 8
            }
            flags
        }
    }

    fun hasActiveSink(): Boolean {
        return AndroidRTCViewSupport.runOnMainThreadSync { hasActiveSinkOnMainThread() }
    }

    private fun hasActiveSinkOnMainThread(): Boolean {
        if (!sinkMatchesCurrentRendererGeneration()) return false
        if (!isSurfaceReady()) return false
        if (!eglInitMatchesCurrentSurface()) return false
        val track = attachedTrack ?: return false
        if (AndroidRTCViewSupport.isLiveVideoTrack(track)) return true
        return rendererHasRecentFramesForCurrentSinkOnMainThread()
    }

    private fun reconcileStaleFirstFrameFlagForAttachedTrackOnMainThread() {
        val attached = attachedTrack ?: return
        if (AndroidRTCViewSupport.isLiveVideoTrack(attached)) return
        if (!hasRenderedFirstFrameSinceSinkAttach) return
        hasRenderedFirstFrameSinceSinkAttach = false
        renderedFramesSinceSinkAttach = 0L
    }

    fun attachedTrackId(): String? {
        return AndroidRTCViewSupport.runOnMainThreadSyncStringNullable {
            attachedTrackIdOnMainThread()
        }
    }

    private fun attachedTrackIdOnMainThread(): String? {
        val track = attachedTrack
        if (track == null) return lastAttachedTrackId
        return try {
            val trackId = track.trackId.trim()
            if (trackId.isNotEmpty()) {
                lastAttachedTrackId = trackId
                trackId
            } else {
                lastAttachedTrackId
            }
        } catch (_: IllegalStateException) {
            lastAttachedTrackId
        }
    }

    fun attachedTrackSharesRendererSink(track: AndroidVideoTrack): Boolean {
        return AndroidRTCViewSupport.runOnMainThreadSync {
            attachedTrackSharesRendererSinkOnMainThread(track)
        }
    }

    private fun attachedTrackSharesRendererSinkOnMainThread(track: AndroidVideoTrack): Boolean {
        val attached = attachedTrack ?: return false
        if (!sinkMatchesCurrentRendererGeneration()) return false
        if (!hasActiveSinkOnMainThread()) return false
        if (rendererHasRecentFramesForCurrentSinkOnMainThread()) {
            val incomingTrackId = trackIdOrNull(track)
            if (incomingTrackId != null && incomingTrackId == lastAttachedTrackId) {
                // Same negotiated id is not enough after SFU receiver rotation; the tile must
                // still be bound to the live platform track instance from the connection map.
                return AndroidRemoteVideoTrackAttachPolicy.tracksShareRendererSinkSource(attached, track)
            }
        }
        if (!hasRenderedFirstFrameSinceSinkAttach) {
            val incomingTrackId = trackIdOrNull(track)
            if (everConfirmedFirstFrameTrackId != null &&
                everConfirmedFirstFrameTrackId == incomingTrackId &&
                AndroidRemoteVideoTrackAttachPolicy.tracksShareRendererSinkSource(attached, track)
            ) {
                return true
            }
            // Before the first frame, still compare platform track identity. Returning false
            // unconditionally made every pre-first-frame probe report sharesSink=false and
            // triggered spurious coordinator sink rebinds on tiles that were already bound
            // to the live receiver wrapper.
            return AndroidRemoteVideoTrackAttachPolicy.tracksShareRendererSinkSource(attached, track)
        }
        return AndroidRemoteVideoTrackAttachPolicy.tracksShareRendererSinkSource(attached, track)
    }

    private fun removeStaleRendererSinkIfNeeded(): AndroidVideoTrack? {
        val staleTrack = attachedTrack ?: return null
        if (AndroidRTCViewSupport.isLiveVideoTrack(staleTrack)) return null
        AndroidRTCViewSupport.logD(
            "AndroidSampleCaptureView",
            "Removing stale renderer sink during attach trackId=${lastAttachedTrackId ?: trackIdOrNull(staleTrack) ?: "<unknown>"}"
        )
        AndroidRTCViewSupport.removeTrackSink(staleTrack, surfaceViewRenderer)
        attachedTrack = null
        rendererHasSink = false
        hasRenderedFirstFrameSinceSinkAttach = false
        return staleTrack
    }

    private fun rememberAttachedTrackId(track: AndroidVideoTrack) {
        trackIdOrNull(track)?.let { lastAttachedTrackId = it }
    }

    private fun trackIdOrNull(track: AndroidVideoTrack): String? {
        return try {
            track.trackId.trim().takeIf { it.isNotEmpty() }
        } catch (_: IllegalStateException) {
            null
        }
    }

    private fun isSameTrackIdWrapperRotation(
        incomingTrackId: String?,
        reboundTrackId: String?,
    ): Boolean {
        if (incomingTrackId.isNullOrEmpty() || reboundTrackId.isNullOrEmpty()) return false
        return incomingTrackId == reboundTrackId
    }

    private fun shouldRebindSameTrackIdStaleWrapper(
        incomingTrackId: String?,
        reboundTrackId: String?,
    ): Boolean {
        if (incomingTrackId.isNullOrEmpty() && !reboundTrackId.isNullOrEmpty()) {
            return true
        }
        if (everConfirmedFirstFrameTrackId != null &&
            everConfirmedFirstFrameTrackId == reboundTrackId
        ) {
            return true
        }
        return isSameTrackIdWrapperRotation(
            incomingTrackId,
            reboundTrackId ?: lastAttachedTrackId
        )
    }

    private fun rememberReconciledRendererDimensions() {
        if (lastSurfaceWidth > 0 && lastSurfaceHeight > 0) {
            lastReconciledRendererWidth = lastSurfaceWidth
            lastReconciledRendererHeight = lastSurfaceHeight
        } else {
            lastReconciledRendererWidth = surfaceViewRenderer.width
            lastReconciledRendererHeight = surfaceViewRenderer.height
        }
    }

    private fun invokeSurfaceReadyRetry() {
        val retry = surfaceReadyRetry ?: return
        surfaceReadyRetry = null
        AndroidRTCViewSupport.postToMainThread(retry)
    }

    private fun attachTrackSinkImmediate(
        track: AndroidVideoTrack,
        previousTrack: AndroidVideoTrack?,
        attachReason: String,
    ): Boolean {
        val width = surfaceViewRenderer.width
        val height = surfaceViewRenderer.height
        if (shouldAllowImmediateEglReinitForCurrentLayout()) {
            logRendererLayoutState("attach_requires_egl_resync reason=$attachReason")
            pendingTrack = track
            attachedTrack = track
            lastRendererWidth = width
            lastRendererHeight = height
            return reinitializeRendererSurfaceForLayoutChange()
        }
        previousTrack?.let { stale ->
            val stalePlatformDiffers = stale !== track
            val staleWrapperEnded = !AndroidRTCViewSupport.isLiveVideoTrack(stale)
            if (stalePlatformDiffers || staleWrapperEnded) {
                AndroidRTCViewSupport.removeTrackSink(stale, surfaceViewRenderer)
                hasRenderedFirstFrameSinceSinkAttach = false
                renderedFramesSinceSinkAttach = 0L
            }
        }
        if (AndroidRTCViewSupport.addTrackSink(
                track,
                surfaceViewRenderer,
                "AndroidSampleCaptureView",
                attachReason
            )
        ) {
            attachedTrack = track
            rendererHasSink = true
            rememberSuccessfulSinkAttach(trackIdOrNull(track))
            rememberAttachedTrackId(track)
            pendingTrack = null
            surfaceReadyRetry = null
            rememberReconciledRendererDimensions()
            rememberEglInitSurfaceDimensions()
            lastRendererWidth = width
            lastRendererHeight = height
            pendingLiveWrapperRebindRequested = false
            logRendererLayoutState("attach_sink_bound reason=$attachReason")
            return true
        }
        rendererHasSink = false
        logRendererLayoutState("attach_sink_bind_failed reason=$attachReason")
        invokeSurfaceReadyRetry()
        return false
    }

    fun attach(track: AndroidVideoTrack): Boolean {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            return attachOnMainThread(track)
        }
        queuedAttachTrack = track
        if (attachPosted) {
            return true
        }
        attachPosted = true
        composeLayoutHandler.post {
            attachPosted = false
            val queued = queuedAttachTrack ?: track
            queuedAttachTrack = null
            attachOnMainThread(queued)
        }
        return true
    }

    fun hasAssignedTrackForRendererInit(): Boolean {
        return pendingTrack != null || attachedTrack != null || queuedAttachTrack != null
    }

    fun markSurfaceRendererInitialized() {
        surfaceRendererInitialized = true
    }

    fun noteIdlePoolFactorySkippedEgl() {
        AndroidRTCViewSupport.logD(
            "AndroidSampleCaptureView",
            "egl_init_idle_pool_factory_skipped participant=$rendererParticipantLabel",
        )
    }

    fun conferenceTileComposeUpdateIsNoOp(): Boolean {
        val host = AndroidRTCViewSupport.aspectFitContainerOrNull(surfaceViewRenderer)
        val width = host?.width ?: 0
        val height = host?.height ?: 0
        val lock = AndroidRTCViewSupport.remoteCameraLayoutLock(surfaceViewRenderer)
        val matchParent = AndroidRTCViewSupport.remoteCameraRendererUsesMatchParent(
            renderer = surfaceViewRenderer,
        )
        val surfaceIsSettledConferenceCell =
            AndroidRendererLayoutPolicy.isLikelySettledSixteenByNineCell(
                surfaceViewRenderer.width,
                surfaceViewRenderer.height,
            )
        val fillsHost = AndroidRTCViewSupport.remoteCameraConferenceLockFillsHost(
            renderer = surfaceViewRenderer,
            layoutLock = lock,
        ) || (
            matchParent && (
                AndroidRendererLayoutPolicy.isLikelySettledSixteenByNineCell(width, height)
                    || surfaceIsSettledConferenceCell
            )
        )
        return AndroidRendererLayoutPolicy.shouldSkipConferenceTileComposeUpdate(
            hostWidth = width,
            hostHeight = height,
            layoutLock = lock,
            lastHostWidth = lastComposeHostWidth,
            lastHostHeight = lastComposeHostHeight,
            lastLayoutLock = lastComposeLayoutLock,
            rendererEglNeedsSurfaceResync = rendererEglNeedsSurfaceResync(),
            conferenceRendererFillsHost = fillsHost,
        )
    }

    fun rememberConferenceTileComposeHost() {
        val host = AndroidRTCViewSupport.aspectFitContainerOrNull(surfaceViewRenderer)
        lastComposeHostWidth = host?.width ?: 0
        lastComposeHostHeight = host?.height ?: 0
        lastComposeLayoutLock = AndroidRTCViewSupport.remoteCameraLayoutLock(surfaceViewRenderer)
    }

    private fun ensureRendererInitializedForAttach(): Boolean {
        if (surfaceRendererInitialized) return true
        val egl = AndroidRTCViewSupport.sharedCaptureEglBase() ?: return false
        return try {
            AndroidRTCViewSupport.initializeSurfaceRenderer(
                surfaceViewRenderer,
                egl,
                false,
                false,
                "AndroidSampleCaptureView",
            )
            surfaceRendererInitialized = true
            rendererDidInitializeOnMainThread()
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun attachOnMainThread(track: AndroidVideoTrack): Boolean {
        if (AndroidRTCViewSupport.isLiveVideoTrack(track)) {
            ensureRendererInitializedForAttach()
        }
        val incomingTrackId = trackIdOrNull(track)
        val queuedSameLiveTrack = (pendingTrack ?: attachedTrack)?.let { queued ->
            AndroidRTCViewSupport.isLiveVideoTrack(track) &&
                AndroidRemoteVideoTrackAttachPolicy.tracksShareRendererSinkSource(queued, track)
        } == true
        if (AndroidRendererLayoutPolicy.shouldSkipRedundantAttachWhileSurfaceNotReady(
                isSurfaceReady(),
                queuedSameLiveTrack,
            )
        ) {
            pendingTrack = track
            attachedTrack = track
            rememberAttachedTrackId(track)
            logRendererLayoutState(
                "attach_skipped_surface_not_ready_already_queued trackId=${incomingTrackId ?: "<unknown>"}"
            )
            return false
        }
        logRendererLayoutState("attach_begin trackId=${incomingTrackId ?: "<unknown>"}")
        val incomingTrackIsLive = AndroidRTCViewSupport.isLiveVideoTrack(track)
        if (incomingTrackIsLive && isSurfaceReady()) {
            val attachedBeforeStaleRemoval = attachedTrack
            val reboundTrackId = incomingTrackId ?: lastAttachedTrackId
            if (attachedBeforeStaleRemoval != null &&
                !AndroidRTCViewSupport.isLiveVideoTrack(attachedBeforeStaleRemoval) &&
                shouldRebindSameTrackIdStaleWrapper(incomingTrackId, reboundTrackId)
            ) {
                val staleHasRecentFrames = shouldDeferLiveWrapperRebindWhileStaleHasRecentFrames(
                    attachedBeforeStaleRemoval,
                    track
                )
                if (staleHasRecentFrames) {
                    if (!hasRenderedFirstFrameSinceSinkAttach) {
                        requestPendingLiveWrapperRebindOnMainThread()
                        return hasActiveSinkOnMainThread()
                    }
                    AndroidRTCViewSupport.logD(
                        "AndroidSampleCaptureView",
                        "Skipping stale-frame defer; confirmed frames require live wrapper EGL swap " +
                            "participant=$rendererParticipantLabel trackId=${reboundTrackId ?: "<unknown>"}"
                    )
                }
                AndroidRTCViewSupport.logD(
                    "AndroidSampleCaptureView",
                    "Rebinding live wrapper via EGL reinit after stale wrapper rotation " +
                        "participant=$rendererParticipantLabel trackId=${reboundTrackId ?: "<unknown>"} " +
                        "rendererGen=$rendererGeneration sinkGen=$sinkBoundGeneration"
                )
                AndroidRTCViewSupport.removeTrackSink(attachedBeforeStaleRemoval, surfaceViewRenderer)
                hasRenderedFirstFrameSinceSinkAttach = false
                renderedFramesSinceSinkAttach = 0L
                rendererHasSink = false
                pendingTrack = track
                attachedTrack = track
                notifySinkAttachWaitersOnMainThread()
                return reinitializeRendererSurfaceForLayoutChange()
            }
        }
        if (!incomingTrackIsLive) {
            if (rendererHasSink &&
                attachedTrack != null &&
                AndroidRTCViewSupport.isLiveVideoTrack(attachedTrack!!)
            ) {
                Log.w(
                    "AndroidSampleCaptureView",
                    "Ignored disposed track attach while live sink remains active trackId=${lastAttachedTrackId ?: "<unknown>"}"
                )
                return hasActiveSinkOnMainThread()
            }
            Log.w(
                "AndroidSampleCaptureView",
                "Ignored non-live track attach before stale sink removal participant=$rendererParticipantLabel " +
                    "incomingTrackId=${incomingTrackId ?: "<unknown>"} attachedTrackId=${lastAttachedTrackId ?: "<unknown>"}"
            )
            return false
        }
        val removedStaleTrack = removeStaleRendererSinkIfNeeded()
        val reboundTrackId = incomingTrackId ?: lastAttachedTrackId
        setupSurfaceCallback()
        var attached = attachedTrack
        if (attached != null &&
            !AndroidRemoteVideoTrackAttachPolicy.tracksShareRendererSinkSource(attached, track)
        ) {
            if (!AndroidRTCViewSupport.isLiveVideoTrack(track) &&
                attached != null &&
                AndroidRTCViewSupport.isLiveVideoTrack(attached) &&
                rendererHasSink &&
                sinkMatchesCurrentRendererGeneration()
            ) {
                Log.w(
                    "AndroidSampleCaptureView",
                    "Ignored stale wrapper attach while live sink remains active participant=$rendererParticipantLabel " +
                        "trackId=${lastAttachedTrackId ?: incomingTrackId ?: "<unknown>"}"
                )
                return hasActiveSinkOnMainThread()
            }
            if (isSurfaceReady()) {
                AndroidRTCViewSupport.logD(
                    "AndroidSampleCaptureView",
                    "Rebinding renderer sink after SFU track wrapper refresh trackId=${lastAttachedTrackId ?: incomingTrackId ?: "<unknown>"}"
                )
                return rebindRendererSinkForTrackRefresh(
                    attached,
                    track,
                    "SFU track wrapper refresh"
                )
            }
            AndroidRTCViewSupport.removeTrackSink(attached, surfaceViewRenderer)
            pendingTrack = track
            attachedTrack = track
            rememberAttachedTrackId(track)
            rendererHasSink = false
            hasRenderedFirstFrameSinceSinkAttach = false
            invokeSurfaceReadyRetry()
            return false
        }
        if (attached != null &&
            sinkMatchesCurrentRendererGeneration() &&
            hasRenderedFirstFrameSinceSinkAttach &&
            isSurfaceReady() &&
            AndroidRTCViewSupport.isLiveVideoTrack(track) &&
            AndroidRemoteVideoTrackAttachPolicy.tracksShareRendererSinkSource(attached, track)
        ) {
            attachedTrack = track
            rememberAttachedTrackId(track)
            pendingTrack = null
            surfaceReadyRetry = null
            AndroidRTCViewSupport.logD("AndroidSampleCaptureView", "Track already attached - surface ready")
            val width = surfaceViewRenderer.width
            val height = surfaceViewRenderer.height
            if (requiresRendererEglReinitForLayout(lastRendererWidth, lastRendererHeight, width, height)) {
                lastRendererWidth = width
                lastRendererHeight = height
                reinitializeRendererSurfaceForLayoutChange()
            } else {
                reconcileAfterRendererLayout(width, height)
            }
            return true
        }
        if (attached != null &&
            !rendererHasSink &&
            isSurfaceReady() &&
            AndroidRTCViewSupport.isLiveVideoTrack(track) &&
            AndroidRemoteVideoTrackAttachPolicy.tracksShareRendererSinkSource(attached, track)
        ) {
            AndroidRTCViewSupport.logD(
                "AndroidSampleCaptureView",
                "Rebinding renderer sink after inactive sink state trackId=${lastAttachedTrackId ?: incomingTrackId ?: "<unknown>"}"
            )
            return attachTrackSinkImmediate(
                track,
                attached,
                "Reattached track after inactive sink state"
            )
        }
        if (attached != null &&
            sinkMatchesCurrentRendererGeneration() &&
            !hasRenderedFirstFrameSinceSinkAttach &&
            isSurfaceReady() &&
            AndroidRTCViewSupport.isLiveVideoTrack(track) &&
            AndroidRemoteVideoTrackAttachPolicy.tracksShareRendererSinkSource(attached, track)
        ) {
            attachedTrack = track
            rememberAttachedTrackId(track)
            pendingTrack = null
            surfaceReadyRetry = null
            AndroidRTCViewSupport.logD(
                "AndroidSampleCaptureView",
                "Track sink already bound - waiting for first rendered frame trackId=${lastAttachedTrackId ?: incomingTrackId ?: "<unknown>"}"
            )
            return true
        }
        if (removedStaleTrack != null && AndroidRTCViewSupport.isLiveVideoTrack(track)) {
            if (shouldRebindSameTrackIdStaleWrapper(incomingTrackId, reboundTrackId) &&
                isSurfaceReady()
            ) {
                pendingTrack = track
                logRendererLayoutState(
                    "attach_requires_egl_reinit_after_same_track_stale_wrapper trackId=${incomingTrackId ?: "<unknown>"}"
                )
                return reinitializeRendererSurfaceForLayoutChange()
            }
            pendingTrack = track
            if (isSurfaceReady()) {
                logRendererLayoutState(
                    "attach_requires_egl_reinit_after_stale_wrapper trackId=${incomingTrackId ?: "<unknown>"}"
                )
                return reinitializeRendererSurfaceForLayoutChange()
            }
            rendererHasSink = false
            invokeSurfaceReadyRetry()
            return false
        }
        if (isSurfaceReady()) {
            val attachedNow = attachTrackSinkImmediate(
                track,
                attachedTrack,
                "Attached track immediately - surface ready"
            )
            logRendererLayoutState(
                "attach_end trackId=${incomingTrackId ?: "<unknown>"} attachReturned=$attachedNow"
            )
            return attachedNow
        }
        pendingTrack = track
        attachedTrack = track
        rendererHasSink = false
        hasRenderedFirstFrameSinceSinkAttach = false
        logRendererLayoutState("attach_queued_surface_not_ready trackId=${incomingTrackId ?: "<unknown>"}")
        AndroidRTCViewSupport.logD("AndroidSampleCaptureView", "Surface not ready, queued track for later attachment")
        AndroidRTCViewSupport.postToMainThread { reconcileAttachedSinkAfterSurfaceEvent() }
        return false
    }

    fun detach(track: AndroidVideoTrack) {
        AndroidRTCViewSupport.removeTrackSink(track, surfaceViewRenderer)
        val incomingTrackId = trackIdOrNull(track)
        if (pendingTrack === track) {
            pendingTrack = null
        }
        val attached = attachedTrack
        if (attached === track ||
            (incomingTrackId != null && incomingTrackId == lastAttachedTrackId)
        ) {
            if (attached != null && attached !== track) {
                AndroidRTCViewSupport.removeTrackSink(attached, surfaceViewRenderer)
            }
            attachedTrack = null
            rendererHasSink = false
            hasRenderedFirstFrameSinceSinkAttach = false
        }
    }

    fun clearSurfaceReadyRetry() {
        surfaceReadyRetry = null
    }
}
