package com.manetho.manetho_capture

import android.Manifest
import android.content.pm.PackageManager
import android.graphics.BitmapFactory
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Size
import android.view.Display
import android.view.Surface
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.DisplayOrientedMeteringPointFactory
import androidx.camera.core.FocusMeteringAction
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageCapture
import androidx.camera.core.ImageCaptureException
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.SurfaceOrientedMeteringPointFactory
import androidx.camera.core.resolutionselector.AspectRatioStrategy
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.exifinterface.media.ExifInterface
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.File
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Dual-resolution CameraX plugin for Manetho Capture:
 * - Preview rendered into a Flutter SurfaceProducer texture (4:3)
 * - ImageAnalysis targeting 4:3 ~640x480 YUV_420_888 (Plane 0 Y bytes only)
 * - Concurrent full-resolution 4:3 ImageCapture without stopping the stream
 */
class ManethoCameraPlugin(
    private val activity: FlutterActivity,
    messenger: BinaryMessenger,
    private val textureRegistry: TextureRegistry,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        const val METHOD_CHANNEL_NAME = "com.manetho.capture/camera"
        const val FRAME_EVENT_CHANNEL_NAME = "com.manetho.capture/frames"
        private const val REQUEST_CODE_CAMERA = 9401
    }

    private val methodChannel = MethodChannel(messenger, METHOD_CHANNEL_NAME)
    private val eventChannel = EventChannel(messenger, FRAME_EVENT_CHANNEL_NAME)
    private val mainHandler = Handler(Looper.getMainLooper())

    private val analysisExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    private val captureExecutor: ExecutorService = Executors.newSingleThreadExecutor()

    @Volatile
    private var frameEventSink: EventChannel.EventSink? = null

    private var cameraProvider: ProcessCameraProvider? = null
    private var camera: Camera? = null
    private var previewUseCase: Preview? = null
    private var analysisUseCase: ImageAnalysis? = null
    private var imageCaptureUseCase: ImageCapture? = null
    private var surfaceProducer: TextureRegistry.SurfaceProducer? = null

    private var pendingPermissionResult: MethodChannel.Result? = null
    private var analysisIntervalMs: Long = 180L
    private var targetAnalysisMaxDim: Int = 640

    private val analysisPaused = AtomicBoolean(false)
    private val isCapturing = AtomicBoolean(false)
    private val isDispatchingFrame = AtomicBoolean(false)
    private val isDestroyed = AtomicBoolean(false)

    // Accessed only on analysisExecutor.
    private var lastAnalysisDispatchMs: Long = 0L
    private var fpsWindowStartMs: Long = 0L
    private var fpsFrameCount: Int = 0
    private var currentPreviewFps: Double = 0.0

    init {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "initialize" -> handleInitialize(call, result)
            "capturePhoto" -> handleCapturePhoto(result)
            "focusAt" -> handleFocusAt(call, result)
            "setAnalysisPaused" -> handleSetAnalysisPaused(call, result)
            "dispose" -> {
                teardownSession()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        frameEventSink = events
    }

    override fun onCancel(arguments: Any?) {
        frameEventSink = null
    }

    fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != REQUEST_CODE_CAMERA) return false

        val pending = pendingPermissionResult ?: return true
        pendingPermissionResult = null

        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        if (granted) {
            startCameraSession(pending)
        } else {
            val permanentlyDenied = !ActivityCompat.shouldShowRequestPermissionRationale(
                activity,
                Manifest.permission.CAMERA,
            )
            if (permanentlyDenied) {
                pending.error(
                    "PERMISSION_DENIED_PERMANENTLY",
                    "Camera permission permanently denied. Enable camera access in Settings.",
                    null,
                )
            } else {
                pending.error(
                    "PERMISSION_DENIED",
                    "Camera permission denied.",
                    null,
                )
            }
        }
        return true
    }

    fun onHostDestroy() {
        if (!isDestroyed.compareAndSet(false, true)) return
        pendingPermissionResult = null
        frameEventSink = null
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        teardownSession()
        analysisExecutor.shutdownNow()
        captureExecutor.shutdownNow()
    }

    private fun handleInitialize(call: MethodCall, result: MethodChannel.Result) {
        analysisIntervalMs =
            (call.argument<Number>("analysisIntervalMs")?.toLong() ?: 180L).coerceAtLeast(33L)
        targetAnalysisMaxDim =
            (call.argument<Number>("targetAnalysisMaxDim")?.toInt() ?: 640).coerceAtLeast(160)

        val hasPermission = ContextCompat.checkSelfPermission(
            activity,
            Manifest.permission.CAMERA,
        ) == PackageManager.PERMISSION_GRANTED

        if (hasPermission) {
            startCameraSession(result)
            return
        }

        if (pendingPermissionResult != null) {
            result.error(
                "CAMERA_INIT_FAILED",
                "Camera permission request is already in progress.",
                null,
            )
            return
        }

        pendingPermissionResult = result
        ActivityCompat.requestPermissions(
            activity,
            arrayOf(Manifest.permission.CAMERA),
            REQUEST_CODE_CAMERA,
        )
    }

    private fun startCameraSession(result: MethodChannel.Result) {
        if (isDestroyed.get()) {
            result.error("CAMERA_INIT_FAILED", "Host activity is destroyed.", null)
            return
        }

        val providerFuture = ProcessCameraProvider.getInstance(activity)
        providerFuture.addListener(
            {
                if (isDestroyed.get()) {
                    result.error("CAMERA_INIT_FAILED", "Host activity is destroyed.", null)
                    return@addListener
                }

                try {
                    val provider = providerFuture.get()
                    teardownSession()
                    cameraProvider = provider

                    val selector = when {
                        provider.hasCamera(CameraSelector.DEFAULT_BACK_CAMERA) ->
                            CameraSelector.DEFAULT_BACK_CAMERA
                        provider.hasCamera(CameraSelector.DEFAULT_FRONT_CAMERA) ->
                            CameraSelector.DEFAULT_FRONT_CAMERA
                        else -> {
                            result.error("NO_CAMERA", "No usable camera found on this device.", null)
                            return@addListener
                        }
                    }

                    val producer = textureRegistry.createSurfaceProducer()
                    surfaceProducer = producer

                    // Align Preview, ImageAnalysis, and ImageCapture to 4:3 so the
                    // centered ROI reticle maps cleanly across preview, analysis, and still.
                    val previewSelector = ResolutionSelector.Builder()
                        .setAspectRatioStrategy(AspectRatioStrategy.RATIO_4_3_FALLBACK_AUTO_STRATEGY)
                        .setResolutionStrategy(
                            ResolutionStrategy(
                                Size(1280, 960),
                                ResolutionStrategy.FALLBACK_RULE_CLOSEST_LOWER_THEN_HIGHER,
                            ),
                        )
                        .build()

                    val preview = Preview.Builder()
                        .setResolutionSelector(previewSelector)
                        .setTargetRotation(Surface.ROTATION_0)
                        .build()

                    val attachPreviewProvider: () -> Unit = {
                        preview.setSurfaceProvider(ContextCompat.getMainExecutor(activity)) { request ->
                            val currentProducer = surfaceProducer
                            if (currentProducer == null || isDestroyed.get()) {
                                request.willNotProvideSurface()
                                return@setSurfaceProvider
                            }
                            val res = request.resolution
                            currentProducer.setSize(res.width, res.height)
                            request.provideSurface(
                                currentProducer.surface,
                                ContextCompat.getMainExecutor(activity),
                            ) {
                                // Surface no longer needed by CameraX.
                            }
                        }
                    }

                    producer.setCallback(
                        object : TextureRegistry.SurfaceProducer.Callback {
                            override fun onSurfaceAvailable() {
                                mainHandler.post {
                                    if (!isDestroyed.get() && previewUseCase === preview) {
                                        attachPreviewProvider()
                                    }
                                }
                            }

                            override fun onSurfaceCleanup() {
                                mainHandler.post {
                                    if (previewUseCase === preview) {
                                        preview.setSurfaceProvider(null)
                                    }
                                }
                            }
                        },
                    )
                    attachPreviewProvider()

                    val targetAnalysisHeight = (targetAnalysisMaxDim * 3) / 4
                    val analysisSelector = ResolutionSelector.Builder()
                        .setAspectRatioStrategy(AspectRatioStrategy.RATIO_4_3_FALLBACK_AUTO_STRATEGY)
                        .setResolutionStrategy(
                            ResolutionStrategy(
                                Size(targetAnalysisMaxDim, targetAnalysisHeight),
                                ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER,
                            ),
                        )
                        .build()

                    val analysis = ImageAnalysis.Builder()
                        .setResolutionSelector(analysisSelector)
                        .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                        .setOutputImageFormat(ImageAnalysis.OUTPUT_IMAGE_FORMAT_YUV_420_888)
                        .setTargetRotation(Surface.ROTATION_0)
                        .build()

                    resetAnalysisMetrics()
                    analysisPaused.set(false)
                    analysis.setAnalyzer(analysisExecutor) { imageProxy ->
                        processAnalysisFrame(imageProxy)
                    }

                    val captureSelector = ResolutionSelector.Builder()
                        .setAspectRatioStrategy(AspectRatioStrategy.RATIO_4_3_FALLBACK_AUTO_STRATEGY)
                        .setResolutionStrategy(ResolutionStrategy.HIGHEST_AVAILABLE_STRATEGY)
                        .build()

                    val capture = ImageCapture.Builder()
                        .setResolutionSelector(captureSelector)
                        .setCaptureMode(ImageCapture.CAPTURE_MODE_MAXIMIZE_QUALITY)
                        .setFlashMode(ImageCapture.FLASH_MODE_OFF)
                        .setTargetRotation(Surface.ROTATION_0)
                        .build()

                    provider.unbindAll()
                    val boundCamera = provider.bindToLifecycle(
                        activity,
                        selector,
                        preview,
                        analysis,
                        capture,
                    )

                    camera = boundCamera
                    previewUseCase = preview
                    analysisUseCase = analysis
                    imageCaptureUseCase = capture

                    val sensorRotation = boundCamera.cameraInfo.sensorRotationDegrees
                    val isRotated90or270 = sensorRotation == 90 || sensorRotation == 270

                    val previewRes = preview.resolutionInfo?.resolution ?: Size(640, 480)
                    val uprightPreviewW = if (isRotated90or270) previewRes.height else previewRes.width
                    val uprightPreviewH = if (isRotated90or270) previewRes.width else previewRes.height

                    val captureRes = capture.resolutionInfo?.resolution ?: Size(4000, 3000)
                    val uprightPhotoW = if (isRotated90or270) captureRes.height else captureRes.width
                    val uprightPhotoH = if (isRotated90or270) captureRes.width else captureRes.height

                    val previewQuarterTurns = if (producer.handlesCropAndRotation()) {
                        0
                    } else {
                        ((sensorRotation / 90) % 4 + 4) % 4
                    }

                    result.success(
                        hashMapOf<String, Any>(
                            "textureId" to producer.id(),
                            "previewWidth" to uprightPreviewW,
                            "previewHeight" to uprightPreviewH,
                            "previewQuarterTurns" to previewQuarterTurns,
                            "photoMaxWidth" to uprightPhotoW,
                            "photoMaxHeight" to uprightPhotoH,
                        ),
                    )
                } catch (e: Exception) {
                    teardownSession()
                    result.error(
                        "CAMERA_INIT_FAILED",
                        "CameraX initialization failed: ${e.message}",
                        null,
                    )
                }
            },
            ContextCompat.getMainExecutor(activity),
        )
    }

    private fun processAnalysisFrame(imageProxy: ImageProxy) {
        try {
            val nowElapsedMs = SystemClock.elapsedRealtime()
            val previewFps = recordPreviewFpsTick(nowElapsedMs)

            if (frameEventSink == null) return
            if (analysisPaused.get()) return
            if (isDispatchingFrame.get()) return
            if (nowElapsedMs - lastAnalysisDispatchMs < analysisIntervalMs) return

            val planes = imageProxy.planes
            if (planes.isEmpty()) return

            val yPlane = planes[0]
            val width = imageProxy.width
            val height = imageProxy.height
            val rowStride = yPlane.rowStride
            val pixelStride = yPlane.pixelStride
            if (width <= 0 || height <= 0 || rowStride <= 0 || pixelStride <= 0) return

            val buffer = yPlane.buffer
            buffer.rewind()
            val requiredLength = ((height - 1) * rowStride + (width - 1) * pixelStride + 1)
                .coerceAtMost(buffer.remaining())
            if (requiredLength <= 0) return

            val yBytes = ByteArray(requiredLength)
            buffer.get(yBytes, 0, requiredLength)

            lastAnalysisDispatchMs = nowElapsedMs
            isDispatchingFrame.set(true)

            val payload = hashMapOf<String, Any>(
                "format" to "yuv420_y",
                "bytes" to yBytes,
                "width" to width,
                "height" to height,
                "bytesPerRow" to rowStride,
                "bytesPerPixel" to pixelStride,
                "timestampMs" to System.currentTimeMillis(),
                "previewFps" to previewFps,
            )

            mainHandler.post {
                try {
                    frameEventSink?.success(payload)
                } finally {
                    isDispatchingFrame.set(false)
                }
            }
        } catch (_: Exception) {
            // Drop individual bad frame cleanly without crashing analyzer thread.
        } finally {
            imageProxy.close()
        }
    }

    private fun recordPreviewFpsTick(nowElapsedMs: Long): Double {
        if (fpsWindowStartMs == 0L) {
            fpsWindowStartMs = nowElapsedMs
            fpsFrameCount = 1
            return currentPreviewFps
        }
        fpsFrameCount++
        val elapsedMs = nowElapsedMs - fpsWindowStartMs
        if (elapsedMs >= 1000L) {
            currentPreviewFps = (fpsFrameCount * 1000.0) / elapsedMs.toDouble()
            fpsFrameCount = 0
            fpsWindowStartMs = nowElapsedMs
        }
        return currentPreviewFps
    }

    private fun resetAnalysisMetrics() {
        lastAnalysisDispatchMs = 0L
        fpsWindowStartMs = 0L
        fpsFrameCount = 0
        currentPreviewFps = 0.0
        isDispatchingFrame.set(false)
    }

    private fun handleCapturePhoto(result: MethodChannel.Result) {
        val capture = imageCaptureUseCase
        if (capture == null || camera == null) {
            result.error("NOT_INITIALIZED", "Camera is not initialized.", null)
            return
        }
        if (!isCapturing.compareAndSet(false, true)) {
            result.error("CAPTURE_IN_PROGRESS", "A photo capture is already in progress.", null)
            return
        }

        val outputFile = File(activity.cacheDir, "manetho_${System.currentTimeMillis()}.jpg")
        val outputOptions = ImageCapture.OutputFileOptions.Builder(outputFile).build()
        val startMs = SystemClock.elapsedRealtime()

        capture.takePicture(
            outputOptions,
            captureExecutor,
            object : ImageCapture.OnImageSavedCallback {
                override fun onImageSaved(outputFileResults: ImageCapture.OutputFileResults) {
                    val captureTimeMs = (SystemClock.elapsedRealtime() - startMs).toInt()
                    try {
                        val (uprightW, uprightH) = readExifOrientedDimensions(outputFile)
                        val fileSizeBytes = outputFile.length()
                        val response = hashMapOf<String, Any>(
                            "path" to outputFile.absolutePath,
                            "width" to uprightW,
                            "height" to uprightH,
                            "fileSizeBytes" to fileSizeBytes,
                            "captureTimeMs" to captureTimeMs,
                        )
                        mainHandler.post {
                            isCapturing.set(false)
                            result.success(response)
                        }
                    } catch (e: Exception) {
                        outputFile.delete()
                        mainHandler.post {
                            isCapturing.set(false)
                            result.error(
                                "CAPTURE_FAILED",
                                "Failed to inspect captured photo: ${e.message}",
                                null,
                            )
                        }
                    }
                }

                override fun onError(exception: ImageCaptureException) {
                    outputFile.delete()
                    mainHandler.post {
                        isCapturing.set(false)
                        result.error(
                            "CAPTURE_FAILED",
                            "ImageCapture failed (${exception.imageCaptureError}): ${exception.message}",
                            null,
                        )
                    }
                }
            },
        )
    }

    /**
     * Reads JPEG pixel dimensions via header decode (`inJustDecodeBounds`) and
     * adjusts for EXIF orientation without allocating the full bitmap in RAM.
     */
    private fun readExifOrientedDimensions(file: File): Pair<Int, Int> {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.absolutePath, bounds)
        var width = bounds.outWidth
        var height = bounds.outHeight

        if (width <= 0 || height <= 0) {
            throw IllegalStateException("Could not decode JPEG bounds (${width}x$height).")
        }

        val exif = ExifInterface(file.absolutePath)
        val orientation = exif.getAttributeInt(
            ExifInterface.TAG_ORIENTATION,
            ExifInterface.ORIENTATION_NORMAL,
        )
        if (orientation == ExifInterface.ORIENTATION_ROTATE_90 ||
            orientation == ExifInterface.ORIENTATION_ROTATE_270 ||
            orientation == ExifInterface.ORIENTATION_TRANSPOSE ||
            orientation == ExifInterface.ORIENTATION_TRANSVERSE
        ) {
            val swapped = width
            width = height
            height = swapped
        }

        return Pair(width, height)
    }

    private fun handleFocusAt(call: MethodCall, result: MethodChannel.Result) {
        val boundCamera = camera
        if (boundCamera == null) {
            result.error("NOT_INITIALIZED", "Camera is not initialized.", null)
            return
        }

        val x = (call.argument<Number>("x")?.toFloat() ?: 0.5f).coerceIn(0f, 1f)
        val y = (call.argument<Number>("y")?.toFloat() ?: 0.5f).coerceIn(0f, 1f)

        try {
            val display = resolveDisplay()
            val factory = if (display != null) {
                DisplayOrientedMeteringPointFactory(display, boundCamera.cameraInfo, 1f, 1f)
            } else {
                SurfaceOrientedMeteringPointFactory(1f, 1f)
            }
            val point = factory.createPoint(x, y)
            val action = FocusMeteringAction.Builder(
                point,
                FocusMeteringAction.FLAG_AF or FocusMeteringAction.FLAG_AE,
            )
                .setAutoCancelDuration(3, TimeUnit.SECONDS)
                .build()
            boundCamera.cameraControl.startFocusAndMetering(action)
        } catch (_: Exception) {
            // Best-effort metering: ignore devices that reject focus/AE points.
        }

        result.success(null)
    }

    private fun handleSetAnalysisPaused(call: MethodCall, result: MethodChannel.Result) {
        val paused = call.argument<Boolean>("paused") ?: false
        analysisPaused.set(paused)
        result.success(null)
    }

    @Suppress("DEPRECATION")
    private fun resolveDisplay(): Display? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            activity.display
        } else {
            activity.windowManager.defaultDisplay
        }
    }

    private fun teardownSession() {
        analysisPaused.set(true)
        isCapturing.set(false)

        try {
            analysisUseCase?.clearAnalyzer()
        } catch (_: Exception) {
        }
        try {
            previewUseCase?.setSurfaceProvider(null)
        } catch (_: Exception) {
        }
        try {
            cameraProvider?.unbindAll()
        } catch (_: Exception) {
        }

        camera = null
        previewUseCase = null
        analysisUseCase = null
        imageCaptureUseCase = null

        try {
            surfaceProducer?.setCallback(null)
            surfaceProducer?.release()
        } catch (_: Exception) {
        }
        surfaceProducer = null
        resetAnalysisMetrics()
    }
}
