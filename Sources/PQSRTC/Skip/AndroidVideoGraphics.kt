package pqsrtc.module

import android.graphics.Matrix
import android.graphics.SurfaceTexture
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLContext
import android.opengl.EGLDisplay
import android.opengl.EGLSurface
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.atomic.AtomicInteger

// Drawing for calls: pictures, where they live, and the views that show them.

/**
 * A picture on its way to a view or to the encoder. Turned clockwise by [rotation] degrees
 * it is upright. Whoever keeps it past the call that delivered it retains it.
 */
class VideoFrame(val buffer: Buffer, val rotation: Int, val timestampNs: Long) {
    /** The picture's pixels. Its maker holds the first reference; the last release gives the memory back. */
    abstract class Buffer(val width: Int, val height: Int, private val onFree: () -> Unit) {
        private val references = AtomicInteger(1)

        fun retain() {
            references.incrementAndGet()
        }

        fun release() {
            if (references.decrementAndGet() == 0) onFree()
        }
    }

    /** Y, then U, then V in direct [memory], without gaps. */
    class I420Buffer(width: Int, height: Int, val memory: ByteBuffer, onFree: () -> Unit) : Buffer(width, height, onFree)

    /**
     * A texture. [transform] takes picture coordinates (origin bottom left) to texture
     * coordinates.
     */
    class TextureBuffer(
        width: Int,
        height: Int,
        val textureId: Int,
        val isExternal: Boolean,
        val transform: Matrix,
        onFree: () -> Unit,
    ) : Buffer(width, height, onFree) {
        /** The same texture seen through [change]. It holds this buffer until it is released. */
        fun transformed(change: Matrix): TextureBuffer {
            retain()
            val combined = Matrix(transform)
            combined.preConcat(change)
            return TextureBuffer(width, height, textureId, isExternal, combined) { release() }
        }
    }

    val rotatedWidth: Int get() = if (rotation % 180 == 0) buffer.width else buffer.height
    val rotatedHeight: Int get() = if (rotation % 180 == 0) buffer.height else buffer.width

    fun retain() = buffer.retain()

    fun release() = buffer.release()
}

interface VideoSink {
    fun onFrame(frame: VideoFrame)
}

object RendererCommon {
    enum class ScalingType { SCALE_ASPECT_FIT, SCALE_ASPECT_FILL }

    interface RendererEvents {
        fun onFirstFrameRendered()
        fun onFrameResolutionChanged(width: Int, height: Int, rotation: Int)
    }

    /** Draws one picture into a viewport. [drawYuv] takes the Y, U and V textures. */
    interface GlDrawer {
        fun drawOes(
            oesTextureId: Int, texMatrix: FloatArray, frameWidth: Int, frameHeight: Int,
            viewportX: Int, viewportY: Int, viewportWidth: Int, viewportHeight: Int,
        )

        fun drawRgb(
            textureId: Int, texMatrix: FloatArray, frameWidth: Int, frameHeight: Int,
            viewportX: Int, viewportY: Int, viewportWidth: Int, viewportHeight: Int,
        )

        fun drawYuv(
            yuvTextures: IntArray, texMatrix: FloatArray, frameWidth: Int, frameHeight: Int,
            viewportX: Int, viewportY: Int, viewportWidth: Int, viewportHeight: Int,
        )

        fun release()
    }

    /** A 3x3 row-major matrix as OpenGL's 4x4 column-major one. */
    fun convertMatrixFromAndroidGraphicsMatrix(matrix: Matrix): FloatArray {
        val v = FloatArray(9)
        matrix.getValues(v)
        return floatArrayOf(
            v[0], v[3], 0f, v[6],
            v[1], v[4], 0f, v[7],
            0f, 0f, 1f, 0f,
            v[2], v[5], 0f, v[8],
        )
    }

    fun convertMatrixToAndroidGraphicsMatrix(m: FloatArray): Matrix {
        val matrix = Matrix()
        matrix.setValues(floatArrayOf(m[0], m[4], m[12], m[1], m[5], m[13], m[3], m[7], m[15]))
        return matrix
    }

    /** Turns, mirrors or scales picture coordinates about the centre. */
    fun aboutCentre(change: (Matrix) -> Unit): Matrix {
        val matrix = Matrix()
        matrix.preTranslate(0.5f, 0.5f)
        change(matrix)
        matrix.preTranslate(-0.5f, -0.5f)
        return matrix
    }
}

object GlUtil {
    fun checkNoGLES2Error(message: String) {
        val error = GLES20.glGetError()
        if (error != GLES20.GL_NO_ERROR) throw RuntimeException("$message: GL error 0x${error.toString(16)}")
    }

    fun createFloatBuffer(values: FloatArray): FloatBuffer {
        val buffer = ByteBuffer.allocateDirect(values.size * 4).order(ByteOrder.nativeOrder()).asFloatBuffer()
        buffer.put(values)
        buffer.rewind()
        return buffer
    }

    fun createTexture(target: Int): Int {
        val ids = IntArray(1)
        GLES20.glGenTextures(1, ids, 0)
        GLES20.glBindTexture(target, ids[0])
        GLES20.glTexParameteri(target, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(target, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_LINEAR)
        GLES20.glTexParameteri(target, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
        GLES20.glTexParameteri(target, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
        GLES20.glBindTexture(target, 0)
        return ids[0]
    }
}

class GlShader(vertex: String, fragment: String) {
    private var program = 0

    init {
        val shaders = listOf(GLES20.GL_VERTEX_SHADER to vertex, GLES20.GL_FRAGMENT_SHADER to fragment).map { (kind, source) ->
            val shader = GLES20.glCreateShader(kind)
            GLES20.glShaderSource(shader, source)
            GLES20.glCompileShader(shader)
            val compiled = IntArray(1)
            GLES20.glGetShaderiv(shader, GLES20.GL_COMPILE_STATUS, compiled, 0)
            if (compiled[0] == 0) throw RuntimeException("shader: ${GLES20.glGetShaderInfoLog(shader)}")
            shader
        }
        program = GLES20.glCreateProgram()
        for (shader in shaders) GLES20.glAttachShader(program, shader)
        GLES20.glLinkProgram(program)
        val linked = IntArray(1)
        GLES20.glGetProgramiv(program, GLES20.GL_LINK_STATUS, linked, 0)
        if (linked[0] == 0) throw RuntimeException("program: ${GLES20.glGetProgramInfoLog(program)}")
        for (shader in shaders) GLES20.glDeleteShader(shader)
    }

    fun useProgram() = GLES20.glUseProgram(program)

    fun getUniformLocation(name: String): Int {
        val location = GLES20.glGetUniformLocation(program, name)
        if (location < 0) throw RuntimeException("no uniform $name")
        return location
    }

    fun setVertexAttribArray(name: String, dimension: Int, values: FloatBuffer) {
        val location = GLES20.glGetAttribLocation(program, name)
        if (location < 0) throw RuntimeException("no attribute $name")
        GLES20.glEnableVertexAttribArray(location)
        GLES20.glVertexAttribPointer(location, dimension, GLES20.GL_FLOAT, false, 0, values)
    }

    fun release() {
        GLES20.glDeleteProgram(program)
        program = 0
    }
}

/** An OpenGL ES 2 context and the one surface it draws to. Used on one thread at a time. */
class EglBase private constructor(shared: EGLContext, attributes: IntArray) {
    private val display: EGLDisplay = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
    private val config: EGLConfig
    private var context: EGLContext
    private var surface: EGLSurface = EGL14.EGL_NO_SURFACE

    init {
        val version = IntArray(2)
        check(EGL14.eglInitialize(display, version, 0, version, 1)) { "eglInitialize: ${error()}" }
        val configs = arrayOfNulls<EGLConfig>(1)
        val count = IntArray(1)
        check(EGL14.eglChooseConfig(display, attributes, 0, configs, 0, 1, count, 0) && count[0] > 0) { "eglChooseConfig: ${error()}" }
        config = configs[0]!!
        context = synchronized(lock) {
            EGL14.eglCreateContext(display, config, shared, intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE), 0)
        }
        check(context != EGL14.EGL_NO_CONTEXT) { "eglCreateContext: ${error()}" }
    }

    /** Gives other contexts this one's textures. */
    val eglBaseContext: EGLContext get() = context

    val surfaceWidth: Int get() = query(EGL14.EGL_WIDTH)
    val surfaceHeight: Int get() = query(EGL14.EGL_HEIGHT)

    fun hasSurface(): Boolean = surface != EGL14.EGL_NO_SURFACE

    fun createSurface(window: Surface) {
        check(!hasSurface()) { "there is a surface already" }
        surface = EGL14.eglCreateWindowSurface(display, config, window, intArrayOf(EGL14.EGL_NONE), 0)
        check(hasSurface()) { "eglCreateWindowSurface: ${error()}" }
    }

    /** For drawing to textures only. */
    fun createPbufferSurface(width: Int, height: Int) {
        check(!hasSurface()) { "there is a surface already" }
        surface = EGL14.eglCreatePbufferSurface(
            display, config, intArrayOf(EGL14.EGL_WIDTH, width, EGL14.EGL_HEIGHT, height, EGL14.EGL_NONE), 0)
        check(hasSurface()) { "eglCreatePbufferSurface: ${error()}" }
    }

    fun makeCurrent() = synchronized(lock) {
        check(EGL14.eglMakeCurrent(display, surface, surface, context)) { "eglMakeCurrent: ${error()}" }
    }

    fun detachCurrent() {
        synchronized(lock) { EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT) }
    }

    fun swapBuffers() {
        synchronized(lock) { EGL14.eglSwapBuffers(display, surface) }
    }

    fun releaseSurface() {
        if (!hasSurface()) return
        EGL14.eglDestroySurface(display, surface)
        surface = EGL14.EGL_NO_SURFACE
    }

    fun release() {
        if (context == EGL14.EGL_NO_CONTEXT) return
        releaseSurface()
        detachCurrent()
        synchronized(lock) { EGL14.eglDestroyContext(display, context) }
        EGL14.eglReleaseThread()
        context = EGL14.EGL_NO_CONTEXT
    }

    private fun query(attribute: Int): Int {
        val value = IntArray(1)
        EGL14.eglQuerySurface(display, surface, attribute, value, 0)
        return value[0]
    }

    private fun error() = "EGL error 0x${EGL14.eglGetError().toString(16)}"

    companion object {
        /** Some drivers deadlock when contexts of two threads change at once. */
        private val lock = Any()

        private val RGB = intArrayOf(
            EGL14.EGL_RED_SIZE, 8, EGL14.EGL_GREEN_SIZE, 8, EGL14.EGL_BLUE_SIZE, 8, EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT)
        val CONFIG_PLAIN = RGB + EGL14.EGL_NONE
        val CONFIG_RGBA = RGB + intArrayOf(EGL14.EGL_ALPHA_SIZE, 8, EGL14.EGL_NONE)
        val CONFIG_PIXEL_BUFFER = RGB + intArrayOf(EGL14.EGL_SURFACE_TYPE, EGL14.EGL_PBUFFER_BIT, EGL14.EGL_NONE)

        fun create(shared: EGLContext = EGL14.EGL_NO_CONTEXT, attributes: IntArray = CONFIG_PLAIN) = EglBase(shared, attributes)
    }
}

/** Runs [work] on this handler's thread and waits for it. False when that thread is gone. */
internal fun Handler.runAndWait(work: () -> Unit): Boolean {
    if (Looper.myLooper() == looper) {
        work()
        return true
    }
    val done = CountDownLatch(1)
    if (!post { try { work() } finally { done.countDown() } }) return false
    done.await()
    return true
}

/**
 * Draws the newest picture on its own thread. Pictures keep their shape: what does not fit
 * the layout's is cut off evenly.
 */
class EglRenderer(private val name: String) : VideoSink {
    private val lock = Any()
    private var handler: Handler? = null
    private var pending: VideoFrame? = null

    @Volatile
    private var isMirrored = false

    @Volatile
    private var layoutAspectRatio = 0f

    // On the drawing thread only.
    private var egl: EglBase? = null
    private var drawer: RendererCommon.GlDrawer? = null
    private var planes: IntArray? = null
    private var hasFailed = false

    fun init(shared: EGLContext, attributes: IntArray, drawer: RendererCommon.GlDrawer) {
        synchronized(lock) {
            check(handler == null) { "$name is in use" }
            val thread = HandlerThread("$name-drawing")
            thread.start()
            val created = Handler(thread.looper)
            created.runAndWait {
                egl = EglBase.create(shared, attributes)
                this.drawer = drawer
                hasFailed = false
            }
            handler = created
        }
    }

    fun setMirror(mirror: Boolean) {
        isMirrored = mirror
    }

    /** Width over height of where the pictures go; 0 leaves them whole. */
    fun setLayoutAspectRatio(ratio: Float) {
        layoutAspectRatio = ratio
    }

    fun createEglSurface(surface: Surface) = post { egl ->
        if (egl.hasSurface() || !surface.isValid) return@post
        egl.createSurface(surface)
        egl.makeCurrent()
        GLES20.glPixelStorei(GLES20.GL_UNPACK_ALIGNMENT, 1)
    }

    /** Returns once nothing draws to the surface any more. */
    fun releaseEglSurface() {
        val handler = synchronized(lock) { handler } ?: return
        handler.runAndWait {
            egl?.detachCurrent()
            egl?.releaseSurface()
        }
    }

    override fun onFrame(frame: VideoFrame) {
        synchronized(lock) {
            val handler = handler ?: return
            frame.retain()
            val waiting = pending
            pending = frame
            waiting?.release() ?: handler.post(::draw)
        }
    }

    fun clearImage(red: Float = 0f, green: Float = 0f, blue: Float = 0f, alpha: Float = 0f) = post { egl ->
        if (!egl.hasSurface()) return@post
        GLES20.glClearColor(red, green, blue, alpha)
        GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT)
        egl.swapBuffers()
    }

    fun release() {
        val handler = synchronized(lock) {
            pending?.release()
            pending = null
            handler.also { handler = null }
        } ?: return
        handler.runAndWait {
            if (egl?.hasSurface() == true) {
                drawer?.release()
                planes?.let { GLES20.glDeleteTextures(3, it, 0) }
            }
            drawer = null
            planes = null
            egl?.release()
            egl = null
        }
        handler.looper.quitSafely()
    }

    private fun post(work: (EglBase) -> Unit) {
        synchronized(lock) { handler }?.post {
            try {
                egl?.let(work)
            } catch (error: RuntimeException) {
                Log.w(name, "Drawing failed", error)
            }
        }
    }

    private fun draw() {
        val frame = synchronized(lock) { pending.also { pending = null } } ?: return
        try {
            val egl = egl ?: return
            if (egl.hasSurface()) draw(frame, egl)
        } catch (error: RuntimeException) {
            if (!hasFailed) Log.e(name, "Drawing a picture failed", error)
            hasFailed = true
        } finally {
            frame.release()
        }
    }

    private fun draw(frame: VideoFrame, egl: EglBase) {
        val drawer = drawer ?: return
        val width = egl.surfaceWidth
        val height = egl.surfaceHeight
        val shape = frame.rotatedWidth / frame.rotatedHeight.toFloat()
        val wanted = if (layoutAspectRatio > 0f) layoutAspectRatio else shape
        val buffer = frame.buffer
        // From a point on the surface to the picture: cut and mirror, then turn. Planes have
        // their first row on top, where textures have it at the bottom.
        val place = RendererCommon.aboutCentre {
            if (buffer is VideoFrame.I420Buffer) it.preScale(1f, -1f)
            it.preRotate(frame.rotation.toFloat())
            it.preScale(
                (if (isMirrored) -1f else 1f) * (if (shape > wanted) wanted / shape else 1f),
                if (shape > wanted) 1f else shape / wanted,
            )
        }
        when (buffer) {
            is VideoFrame.I420Buffer -> {
                val textures = planes ?: IntArray(3) { GlUtil.createTexture(GLES20.GL_TEXTURE_2D) }.also { planes = it }
                upload(buffer, textures)
                val matrix = RendererCommon.convertMatrixFromAndroidGraphicsMatrix(place)
                drawer.drawYuv(textures, matrix, frame.rotatedWidth, frame.rotatedHeight, 0, 0, width, height)
            }
            is VideoFrame.TextureBuffer -> {
                val combined = Matrix(buffer.transform)
                combined.preConcat(place)
                val matrix = RendererCommon.convertMatrixFromAndroidGraphicsMatrix(combined)
                if (buffer.isExternal) {
                    drawer.drawOes(buffer.textureId, matrix, frame.rotatedWidth, frame.rotatedHeight, 0, 0, width, height)
                } else {
                    drawer.drawRgb(buffer.textureId, matrix, frame.rotatedWidth, frame.rotatedHeight, 0, 0, width, height)
                }
            }
        }
        egl.swapBuffers()
    }

    private fun upload(buffer: VideoFrame.I420Buffer, textures: IntArray) {
        val chromaWidth = (buffer.width + 1) / 2
        val chromaHeight = (buffer.height + 1) / 2
        val memory = buffer.memory.duplicate()
        var offset = 0
        for (index in 0 until 3) {
            val width = if (index == 0) buffer.width else chromaWidth
            val height = if (index == 0) buffer.height else chromaHeight
            memory.position(offset)
            offset += width * height
            GLES20.glActiveTexture(GLES20.GL_TEXTURE0 + index)
            GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, textures[index])
            GLES20.glTexImage2D(
                GLES20.GL_TEXTURE_2D, 0, GLES20.GL_LUMINANCE, width, height, 0, GLES20.GL_LUMINANCE, GLES20.GL_UNSIGNED_BYTE, memory)
        }
    }
}

/** Shows a track's pictures. It measures itself to their shape, or to all the room it is given. */
open class SurfaceViewRenderer(context: android.content.Context?, attributes: android.util.AttributeSet? = null) :
    SurfaceView(context, attributes), VideoSink, SurfaceHolder.Callback {
    private val renderer = EglRenderer("RemoteVideo")
    private var events: RendererCommon.RendererEvents? = null

    // On the main thread only.
    private var scalingType = RendererCommon.ScalingType.SCALE_ASPECT_FIT
    private var pictureWidth = 0
    private var pictureHeight = 0

    private val sizeLock = Any()
    private var hasShownPicture = false
    private var lastWidth = 0
    private var lastHeight = 0
    private var lastRotation = 0

    init {
        holder.addCallback(this)
    }

    fun init(shared: EGLContext, events: RendererCommon.RendererEvents?) {
        synchronized(sizeLock) {
            this.events = events
            hasShownPicture = false
            lastWidth = 0
            lastHeight = 0
            lastRotation = 0
        }
        pictureWidth = 0
        pictureHeight = 0
        renderer.init(shared, EglBase.CONFIG_PLAIN, RoundedRectGlDrawer())
        // After a release the surface is still there and nobody reports it again.
        holder.surface?.takeIf { it.isValid }?.let(renderer::createEglSurface)
    }

    fun release() = renderer.release()

    fun setMirror(mirror: Boolean) = renderer.setMirror(mirror)

    fun clearImage() = renderer.clearImage()

    fun setScalingType(type: RendererCommon.ScalingType) {
        scalingType = type
        requestLayout()
    }

    override fun onFrame(frame: VideoFrame) {
        noteSize(frame)
        renderer.onFrame(frame)
    }

    private fun noteSize(frame: VideoFrame) {
        val events: RendererCommon.RendererEvents?
        val isFirst: Boolean
        val changed: Boolean
        synchronized(sizeLock) {
            events = this.events
            isFirst = !hasShownPicture
            hasShownPicture = true
            changed = frame.buffer.width != lastWidth || frame.buffer.height != lastHeight || frame.rotation != lastRotation
            lastWidth = frame.buffer.width
            lastHeight = frame.buffer.height
            lastRotation = frame.rotation
        }
        if (isFirst) events?.onFirstFrameRendered()
        if (!changed) return
        events?.onFrameResolutionChanged(frame.buffer.width, frame.buffer.height, frame.rotation)
        val width = frame.rotatedWidth
        val height = frame.rotatedHeight
        post {
            pictureWidth = width
            pictureHeight = height
            requestLayout()
        }
    }

    override fun onMeasure(widthSpec: Int, heightSpec: Int) {
        val maxWidth = getDefaultSize(Int.MAX_VALUE, widthSpec)
        val maxHeight = getDefaultSize(Int.MAX_VALUE, heightSpec)
        var width = maxWidth
        var height = maxHeight
        if (scalingType == RendererCommon.ScalingType.SCALE_ASPECT_FIT && pictureWidth > 0 && pictureHeight > 0) {
            val shape = pictureWidth / pictureHeight.toFloat()
            width = minOf(maxWidth, Math.round(maxHeight * shape))
            height = minOf(maxHeight, Math.round(maxWidth / shape))
        }
        if (MeasureSpec.getMode(widthSpec) == MeasureSpec.EXACTLY) width = maxWidth
        if (MeasureSpec.getMode(heightSpec) == MeasureSpec.EXACTLY) height = maxHeight
        setMeasuredDimension(width, height)
    }

    override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
        if (bottom > top) renderer.setLayoutAspectRatio((right - left) / (bottom - top).toFloat())
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        renderer.createEglSurface(holder.surface)
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}

    override fun surfaceDestroyed(holder: SurfaceHolder) = renderer.releaseEglSurface()
}

/** Reads a texture back as an upright I420 picture. Used on the GL thread it was made on. */
class PictureReader {
    private val quad = GlUtil.createFloatBuffer(floatArrayOf(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f))
    private val corners = GlUtil.createFloatBuffer(floatArrayOf(0f, 0f, 1f, 0f, 0f, 1f, 1f, 1f))
    private val shaders = arrayOfNulls<GlShader>(2)
    private var frameBuffer = 0
    private var texture = 0

    /**
     * The last picture read: rows of [stride] bytes, first the [height] luma rows, then
     * the chroma rows with U in their left half and V in their right.
     */
    var memory: ByteBuffer? = null
        private set
    var stride = 0
        private set
    var width = 0
        private set
    var height = 0
        private set

    fun read(picture: VideoFrame.TextureBuffer, rotation: Int): ByteBuffer {
        val isTurned = rotation % 180 != 0
        prepare(if (isTurned) picture.height else picture.width, if (isTurned) picture.width else picture.height)
        val memory = memory!!
        // Rows are read from the bottom up, so the picture is drawn upside down.
        val place = RendererCommon.aboutCentre {
            it.preRotate(rotation.toFloat())
            it.preScale(1f, -1f)
        }
        // Columns past the picture's width repeat its edge.
        place.preScale(stride / width.toFloat(), 1f)
        val combined = Matrix(picture.transform)
        combined.preConcat(place)
        val matrix = RendererCommon.convertMatrixFromAndroidGraphicsMatrix(combined)

        val kind = if (picture.isExternal) 0 else 1
        val target = if (picture.isExternal) GLES11Ext.GL_TEXTURE_EXTERNAL_OES else GLES20.GL_TEXTURE_2D
        val shader = shaders[kind] ?: GlShader(VERTEX, fragment(picture.isExternal)).also { shaders[kind] = it }
        shader.useProgram()
        GLES20.glUniform1i(shader.getUniformLocation("tex"), 0)
        GLES20.glUniformMatrix4fv(shader.getUniformLocation("tex_mat"), 1, false, matrix, 0)
        shader.setVertexAttribArray("in_pos", 2, quad)
        shader.setVertexAttribArray("in_tc", 2, corners)
        GLES20.glDisable(GLES20.GL_BLEND)
        GLES20.glActiveTexture(GLES20.GL_TEXTURE0)
        GLES20.glBindTexture(target, picture.textureId)
        GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, frameBuffer)

        val step = shader.getUniformLocation("step")
        val weights = shader.getUniformLocation("weights")
        val chromaHeight = (height + 1) / 2
        fun plane(x: Int, y: Int, columns: Int, rows: Int, weight: FloatArray) {
            // One pixel drawn holds four samples: a step is the way from one to the next.
            GLES20.glUniform2f(step, matrix[0] / (columns * 4), matrix[1] / (columns * 4))
            GLES20.glUniform4fv(weights, 1, weight, 0)
            GLES20.glViewport(x, y, columns, rows)
            GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
        }
        plane(0, 0, stride / 4, height, LUMA)
        plane(0, height, stride / 8, chromaHeight, BLUE)
        plane(stride / 8, height, stride / 8, chromaHeight, RED)
        memory.rewind()
        GLES20.glReadPixels(0, 0, stride / 4, height + chromaHeight, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, memory)
        GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, 0)
        GLES20.glBindTexture(target, 0)
        GlUtil.checkNoGLES2Error("PictureReader.read")
        return memory
    }

    private fun prepare(width: Int, height: Int) {
        if (memory != null && this.width == width && this.height == height) return
        this.width = width
        this.height = height
        stride = (width + 7) / 8 * 8
        val rows = height + (height + 1) / 2
        memory = ByteBuffer.allocateDirect(stride * rows)
        if (texture == 0) {
            texture = GlUtil.createTexture(GLES20.GL_TEXTURE_2D)
            val ids = IntArray(1)
            GLES20.glGenFramebuffers(1, ids, 0)
            frameBuffer = ids[0]
        }
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, texture)
        GLES20.glTexImage2D(
            GLES20.GL_TEXTURE_2D, 0, GLES20.GL_RGBA, stride / 4, rows, 0, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, null)
        GLES20.glBindTexture(GLES20.GL_TEXTURE_2D, 0)
        GLES20.glBindFramebuffer(GLES20.GL_FRAMEBUFFER, frameBuffer)
        GLES20.glFramebufferTexture2D(
            GLES20.GL_FRAMEBUFFER, GLES20.GL_COLOR_ATTACHMENT0, GLES20.GL_TEXTURE_2D, texture, 0)
    }

    fun release() {
        for (shader in shaders) shader?.release()
        shaders.fill(null)
        if (texture != 0) {
            GLES20.glDeleteTextures(1, intArrayOf(texture), 0)
            GLES20.glDeleteFramebuffers(1, intArrayOf(frameBuffer), 0)
        }
        texture = 0
        frameBuffer = 0
        memory = null
    }

    private companion object {
        // BT.601, limited range: weights of red, green and blue, and the offset.
        val LUMA = floatArrayOf(0.256788f, 0.504129f, 0.0979059f, 0.0627451f)
        val BLUE = floatArrayOf(-0.148223f, -0.290993f, 0.439216f, 0.501961f)
        val RED = floatArrayOf(0.439216f, -0.367788f, -0.0714274f, 0.501961f)

        const val VERTEX =
            "varying vec2 tc;\n" +
                "attribute vec4 in_pos;\n" +
                "attribute vec4 in_tc;\n" +
                "uniform mat4 tex_mat;\n" +
                "void main() {\n" +
                "  gl_Position = in_pos;\n" +
                "  tc = (tex_mat * in_tc).xy;\n" +
                "}\n"

        fun fragment(isExternal: Boolean) =
            (if (isExternal) "#extension GL_OES_EGL_image_external : require\n" else "") +
                "precision highp float;\n" +
                "varying vec2 tc;\n" +
                (if (isExternal) "uniform samplerExternalOES tex;\n" else "uniform sampler2D tex;\n") +
                "uniform vec2 step;\n" +
                "uniform vec4 weights;\n" +
                "float value(float place) {\n" +
                "  return dot(weights.rgb, texture2D(tex, tc + place * step).rgb) + weights.a;\n" +
                "}\n" +
                "void main() {\n" +
                "  gl_FragColor = vec4(value(-1.5), value(-0.5), value(0.5), value(1.5));\n" +
                "}\n"
    }
}

/**
 * A texture the camera or the screen draws to, with the thread its pictures come on, whose
 * GL context stays current. One picture is out at a time: the next is taken when it has been
 * released.
 */
class CaptureTexture private constructor(val handler: Handler, private val egl: EglBase) {
    private val textureId = GlUtil.createTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES)
    /** For this thread's pictures. */
    val reader = PictureReader()
    val surfaceTexture = SurfaceTexture(textureId)

    // On the handler's thread only.
    private var width = 0
    private var height = 0
    private var interval = 0L
    private var nextAt = 0L
    private var isWaiting = false
    private var listener: ((VideoFrame) -> Unit)? = null
    private var hasNew = false
    private var isOut = false
    private var isDisposed = false

    init {
        surfaceTexture.setOnFrameAvailableListener({
            hasNew = true
            deliver()
        }, handler)
    }

    /**
     * Delivers pictures of [width] by [height], starting with the next one drawn, and at most
     * one every [interval] milliseconds. The last one drawn always comes.
     */
    fun start(width: Int, height: Int, interval: Long = 0, listener: (VideoFrame) -> Unit) {
        handler.runAndWait {
            if (isDisposed) return@runAndWait
            this.width = width
            this.height = height
            this.interval = interval
            surfaceTexture.setDefaultBufferSize(width, height)
            if (hasNew && !isOut) {
                surfaceTexture.updateTexImage()
                hasNew = false
            }
            this.listener = listener
        }
    }

    /** No picture is delivered after this returns. */
    fun stop() {
        handler.runAndWait { listener = null }
    }

    fun dispose() {
        handler.runAndWait {
            if (isDisposed) return@runAndWait
            isDisposed = true
            listener = null
            if (!isOut) free()
        }
    }

    private fun deliver() {
        val listener = listener ?: return
        if (!hasNew || isOut || isDisposed) return
        val now = SystemClock.uptimeMillis()
        if (now < nextAt) {
            if (!isWaiting) handler.postAtTime({
                isWaiting = false
                deliver()
            }, nextAt)
            isWaiting = true
            return
        }
        nextAt = now + interval
        hasNew = false
        isOut = true
        surfaceTexture.updateTexImage()
        val matrix = FloatArray(16)
        surfaceTexture.getTransformMatrix(matrix)
        val buffer = VideoFrame.TextureBuffer(
            width, height, textureId, true, RendererCommon.convertMatrixToAndroidGraphicsMatrix(matrix),
        ) { handler.post(::taken) }
        val frame = VideoFrame(buffer, 0, surfaceTexture.timestamp)
        try {
            listener(frame)
        } catch (error: RuntimeException) {
            Log.w("CaptureTexture", "A captured picture was lost", error)
        } finally {
            frame.release()
        }
    }

    private fun taken() {
        isOut = false
        if (isDisposed) free() else deliver()
    }

    private fun free() {
        reader.release()
        GLES20.glDeleteTextures(1, intArrayOf(textureId), 0)
        surfaceTexture.release()
        egl.release()
        handler.looper.quitSafely()
    }

    companion object {
        fun create(threadName: String, shared: EGLContext): CaptureTexture? {
            val thread = HandlerThread(threadName)
            thread.start()
            val handler = Handler(thread.looper)
            var created: CaptureTexture? = null
            handler.runAndWait {
                try {
                    val egl = EglBase.create(shared, EglBase.CONFIG_PIXEL_BUFFER)
                    egl.createPbufferSurface(1, 1)
                    egl.makeCurrent()
                    created = CaptureTexture(handler, egl)
                } catch (error: RuntimeException) {
                    Log.e("CaptureTexture", "No GL context for $threadName", error)
                }
            }
            if (created == null) thread.quitSafely()
            return created
        }
    }
}
