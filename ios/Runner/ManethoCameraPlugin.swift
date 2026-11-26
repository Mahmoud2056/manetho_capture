import Accelerate
import AVFoundation
import Flutter
import ImageIO
import UIKit

/// Dual-resolution AVFoundation plugin for Manetho Capture:
/// - Full preview CVPixelBuffer rendered zero-copy via FlutterTexture (portrait)
/// - Throttled ~640px vImage-downscaled BGRA8888 frames emitted over EventChannel
/// - Concurrent full-resolution (~12 MP) JPEG capture via AVCapturePhotoOutput
///   without stopping or restarting the AVCaptureSession.
final class ManethoCameraPlugin: NSObject,
  FlutterPlugin,
  FlutterStreamHandler,
  FlutterTexture,
  AVCaptureVideoDataOutputSampleBufferDelegate,
  AVCapturePhotoCaptureDelegate
{
  static let methodChannelName = "com.manetho.capture/camera"
  static let frameEventChannelName = "com.manetho.capture/frames"

  private let textureRegistry: FlutterTextureRegistry
  private let sessionQueue = DispatchQueue(
    label: "com.manetho.capture.session",
    qos: .userInitiated
  )
  private let videoOutputQueue = DispatchQueue(
    label: "com.manetho.capture.video",
    qos: .userInteractive
  )

  private let pixelBufferLock = NSLock()
  private var latestPixelBuffer: CVPixelBuffer?

  private let stateLock = NSLock()
  private var eventSink: FlutterEventSink?
  private var analysisPaused: Bool = false
  private var isDispatchingFrame: Bool = false
  private var analysisIntervalSec: CFTimeInterval = 0.180
  private var targetAnalysisMaxDim: Int = 640
  private var registeredTextureId: Int64?

  // Accessed strictly on sessionQueue.
  private var captureSession: AVCaptureSession?
  private var videoDevice: AVCaptureDevice?
  private var videoOutput: AVCaptureVideoDataOutput?
  private var photoOutput: AVCapturePhotoOutput?
  private var configuredMaxPhotoDimensions: CMVideoDimensions?
  private var isCapturingPhoto: Bool = false
  private var pendingCaptureResult: FlutterResult?
  private var captureStartTime: CFAbsoluteTime = 0

  // Accessed strictly on videoOutputQueue.
  private var lastAnalysisDispatchTime: CFTimeInterval = 0
  private var fpsWindowStartTime: CFTimeInterval = 0
  private var fpsFrameCount: Int = 0
  private var currentPreviewFps: Double = 0.0

  private var methodChannel: FlutterMethodChannel?
  private var eventChannel: FlutterEventChannel?

  init(textureRegistry: FlutterTextureRegistry) {
    self.textureRegistry = textureRegistry
    super.init()
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let instance = ManethoCameraPlugin(textureRegistry: registrar.textures())
    let methodChannel = FlutterMethodChannel(
      name: methodChannelName,
      binaryMessenger: registrar.messenger()
    )
    let eventChannel = FlutterEventChannel(
      name: frameEventChannelName,
      binaryMessenger: registrar.messenger()
    )
    instance.methodChannel = methodChannel
    instance.eventChannel = eventChannel
    registrar.addMethodCallDelegate(instance, channel: methodChannel)
    eventChannel.setStreamHandler(instance)
  }

  // MARK: - FlutterPlugin (MethodChannel)

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "initialize":
      handleInitialize(call, result: result)
    case "capturePhoto":
      handleCapturePhoto(result: result)
    case "focusAt":
      handleFocusAt(call, result: result)
    case "setAnalysisPaused":
      handleSetAnalysisPaused(call, result: result)
    case "dispose":
      handleDispose(result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - FlutterStreamHandler (EventChannel)

  func onListen(
    withArguments arguments: Any?,
    eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    stateLock.lock()
    eventSink = events
    stateLock.unlock()
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    stateLock.lock()
    eventSink = nil
    stateLock.unlock()
    return nil
  }

  // MARK: - FlutterTexture

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    pixelBufferLock.lock()
    defer { pixelBufferLock.unlock() }
    guard let buffer = latestPixelBuffer else { return nil }
    return Unmanaged.passRetained(buffer)
  }

  // MARK: - Initialize & Permissions

  private func handleInitialize(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    let args = call.arguments as? [String: Any]
    let intervalMs = max(33, (args?["analysisIntervalMs"] as? NSNumber)?.intValue ?? 180)
    let targetMaxDim = max(160, (args?["targetAnalysisMaxDim"] as? NSNumber)?.intValue ?? 640)

    stateLock.lock()
    analysisIntervalSec = Double(intervalMs) / 1000.0
    targetAnalysisMaxDim = targetMaxDim
    analysisPaused = false
    isDispatchingFrame = false
    stateLock.unlock()

    let status = AVCaptureDevice.authorizationStatus(for: .video)
    switch status {
    case .authorized:
      startSessionOnQueue(result: result)
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
        guard let self = self else { return }
        if granted {
          self.startSessionOnQueue(result: result)
        } else {
          DispatchQueue.main.async {
            result(
              FlutterError(
                code: "PERMISSION_DENIED",
                message: "Camera permission denied.",
                details: nil
              )
            )
          }
        }
      }
    case .denied, .restricted:
      result(
        FlutterError(
          code: "PERMISSION_DENIED_PERMANENTLY",
          message: "Camera permission denied. Enable camera access in Settings.",
          details: nil
        )
      )
    @unknown default:
      result(
        FlutterError(
          code: "PERMISSION_DENIED",
          message: "Camera permission status unavailable.",
          details: nil
        )
      )
    }
  }

  private func startSessionOnQueue(result: @escaping FlutterResult) {
    sessionQueue.async { [weak self] in
      guard let self = self else { return }
      self.teardownSessionLocked()

      guard let device = AVCaptureDevice.default(
        .builtInWideAngleCamera,
        for: .video,
        position: .back
      ) ?? AVCaptureDevice.default(for: .video) else {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "NO_CAMERA",
              message: "No usable camera found on this device.",
              details: nil
            )
          )
        }
        return
      }

      let session = AVCaptureSession()
      session.beginConfiguration()

      if session.canSetSessionPreset(.photo) {
        session.sessionPreset = .photo
      }

      do {
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
          session.commitConfiguration()
          DispatchQueue.main.async {
            result(
              FlutterError(
                code: "CAMERA_INIT_FAILED",
                message: "Could not add camera input to AVCaptureSession.",
                details: nil
              )
            )
          }
          return
        }
        session.addInput(input)
      } catch {
        session.commitConfiguration()
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "CAMERA_INIT_FAILED",
              message: "Failed to create camera input: \(error.localizedDescription)",
              details: nil
            )
          )
        }
        return
      }

      // Video data output: BGRA8888 only (width/height keys are ignored under .photo).
      let vOutput = AVCaptureVideoDataOutput()
      vOutput.videoSettings = [
        kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
      ]
      vOutput.alwaysDiscardsLateVideoFrames = true
      vOutput.setSampleBufferDelegate(self, queue: self.videoOutputQueue)

      guard session.canAddOutput(vOutput) else {
        session.commitConfiguration()
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "CAMERA_INIT_FAILED",
              message: "Could not add AVCaptureVideoDataOutput.",
              details: nil
            )
          )
        }
        return
      }
      session.addOutput(vOutput)

      if let videoConnection = vOutput.connection(with: .video) {
        self.applyPortraitOrientation(to: videoConnection)
      }

      // Photo output bound concurrently for full-res stills without stopping stream.
      let pOutput = AVCapturePhotoOutput()
      guard session.canAddOutput(pOutput) else {
        session.commitConfiguration()
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "CAMERA_INIT_FAILED",
              message: "Could not add AVCapturePhotoOutput.",
              details: nil
            )
          )
        }
        return
      }
      session.addOutput(pOutput)

      pOutput.maxPhotoQualityPrioritization = .balanced

      let selectedPhotoDims: CMVideoDimensions
      if #available(iOS 16.0, *) {
        let sorted = device.activeFormat.supportedMaxPhotoDimensions.sorted {
          Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height)
        }
        if let bestUpTo16MP = sorted.last(where: {
          Int64($0.width) * Int64($0.height) <= 16_000_000
        }) {
          selectedPhotoDims = bestUpTo16MP
        } else if let largest = sorted.last {
          selectedPhotoDims = largest
        } else {
          selectedPhotoDims = CMVideoFormatDescriptionGetDimensions(
            device.activeFormat.formatDescription
          )
        }
        pOutput.maxPhotoDimensions = selectedPhotoDims
        self.configuredMaxPhotoDimensions = selectedPhotoDims
      } else {
        pOutput.isHighResolutionCaptureEnabled = true
        selectedPhotoDims = CMVideoFormatDescriptionGetDimensions(
          device.activeFormat.formatDescription
        )
        self.configuredMaxPhotoDimensions = nil
      }

      if let photoConnection = pOutput.connection(with: .video) {
        self.applyPortraitOrientation(to: photoConnection)
      }

      session.commitConfiguration()

      // Configure continuous autofocus & exposure best-effort.
      do {
        try device.lockForConfiguration()
        if device.isFocusModeSupported(.continuousAutoFocus) {
          device.focusMode = .continuousAutoFocus
        }
        if device.isExposureModeSupported(.continuousAutoExposure) {
          device.exposureMode = .continuousAutoExposure
        }
        device.unlockForConfiguration()
      } catch {
        // Non-fatal if device rejects lockForConfiguration.
      }

      self.captureSession = session
      self.videoDevice = device
      self.videoOutput = vOutput
      self.photoOutput = pOutput
      self.isCapturingPhoto = false
      self.pendingCaptureResult = nil

      self.videoOutputQueue.sync {
        self.lastAnalysisDispatchTime = 0
        self.fpsWindowStartTime = 0
        self.fpsFrameCount = 0
        self.currentPreviewFps = 0.0
      }

      let textureId: Int64 = DispatchQueue.main.sync {
        self.textureRegistry.register(self)
      }
      self.stateLock.lock()
      self.registeredTextureId = textureId
      self.analysisPaused = false
      self.isDispatchingFrame = false
      self.stateLock.unlock()

      session.startRunning()

      let activeDims = CMVideoFormatDescriptionGetDimensions(
        device.activeFormat.formatDescription
      )
      // Video connection rotates the buffer upright to portrait (quarterTurns = 0).
      let previewW = Int(min(activeDims.width, activeDims.height))
      let previewH = Int(max(activeDims.width, activeDims.height))
      let photoMaxW = Int(min(selectedPhotoDims.width, selectedPhotoDims.height))
      let photoMaxH = Int(max(selectedPhotoDims.width, selectedPhotoDims.height))

      let response: [String: Any] = [
        "textureId": textureId,
        "previewWidth": previewW > 0 ? previewW : 480,
        "previewHeight": previewH > 0 ? previewH : 640,
        "previewQuarterTurns": 0,
        "photoMaxWidth": photoMaxW > 0 ? photoMaxW : 3024,
        "photoMaxHeight": photoMaxH > 0 ? photoMaxH : 4032,
      ]

      DispatchQueue.main.async {
        result(response)
      }
    }
  }

  private func applyPortraitOrientation(to connection: AVCaptureConnection) {
    if #available(iOS 17.0, *) {
      if connection.isVideoRotationAngleSupported(90) {
        connection.videoRotationAngle = 90
      }
    } else if connection.isVideoOrientationSupported {
      connection.videoOrientation = .portrait
    }
  }

  // MARK: - Video Stream (FlutterTexture + vImage Downscale)

  func captureOutput(
    _ output: AVCaptureOutput,
    didOutput sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
      return
    }

    // 1. Always push the latest upright CVPixelBuffer to FlutterTexture (~30 FPS).
    pixelBufferLock.lock()
    latestPixelBuffer = pixelBuffer
    pixelBufferLock.unlock()

    stateLock.lock()
    let texId = registeredTextureId
    let paused = analysisPaused
    let hasSink = (eventSink != nil)
    let busyDispatching = isDispatchingFrame
    let intervalSec = analysisIntervalSec
    let targetMaxDim = targetAnalysisMaxDim
    stateLock.unlock()

    if let texId = texId {
      textureRegistry.textureFrameAvailable(texId)
    }

    // 2. Measure true native camera preview FPS prior to analysis throttling.
    let nowSec = CACurrentMediaTime()
    let previewFps = recordPreviewFpsTick(nowSec: nowSec)

    if !hasSink || paused || busyDispatching {
      return
    }
    if (nowSec - lastAnalysisDispatchTime) < intervalSec {
      return
    }

    // 3. Downscale BGRA8888 via vImage using CVPixelBufferGetBytesPerRow.
    guard let scaled = downscaleBgraPixelBuffer(
      pixelBuffer,
      targetMaxDim: targetMaxDim
    ) else {
      return
    }

    lastAnalysisDispatchTime = nowSec
    stateLock.lock()
    isDispatchingFrame = true
    stateLock.unlock()

    let payload: [String: Any] = [
      "format": "bgra8888",
      "bytes": FlutterStandardTypedData(bytes: scaled.data),
      "width": scaled.width,
      "height": scaled.height,
      "bytesPerRow": scaled.bytesPerRow,
      "bytesPerPixel": 4,
      "timestampMs": Int64(Date().timeIntervalSince1970 * 1000.0),
      "previewFps": previewFps,
    ]

    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.stateLock.lock()
      let sink = self.eventSink
      self.stateLock.unlock()

      sink?(payload)

      self.stateLock.lock()
      self.isDispatchingFrame = false
      self.stateLock.unlock()
    }
  }

  private func downscaleBgraPixelBuffer(
    _ pixelBuffer: CVPixelBuffer,
    targetMaxDim: Int
  ) -> (data: Data, width: Int, height: Int, bytesPerRow: Int)? {
    let lockStatus = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    guard lockStatus == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

    guard let srcBase = CVPixelBufferGetBaseAddress(pixelBuffer) else {
      return nil
    }
    let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
    let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
    let srcRowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
    guard srcWidth > 0, srcHeight > 0, srcRowBytes >= srcWidth * 4 else {
      return nil
    }

    let maxSrc = max(srcWidth, srcHeight)
    let dstWidth: Int
    let dstHeight: Int
    if maxSrc <= targetMaxDim {
      dstWidth = srcWidth
      dstHeight = srcHeight
    } else {
      let scale = Double(targetMaxDim) / Double(maxSrc)
      dstWidth = max(2, Int((Double(srcWidth) * scale).rounded()) & ~1)
      dstHeight = max(2, Int((Double(srcHeight) * scale).rounded()) & ~1)
    }

    let dstRowBytes = dstWidth * 4
    var outData = Data(count: dstRowBytes * dstHeight)

    var srcBuffer = vImage_Buffer(
      data: srcBase,
      height: vImagePixelCount(srcHeight),
      width: vImagePixelCount(srcWidth),
      rowBytes: srcRowBytes
    )

    let scaleError: vImage_Error = outData.withUnsafeMutableBytes { rawBuf in
      guard let dstBase = rawBuf.baseAddress else {
        return kvImageNullPointerArgument
      }
      var dstBuffer = vImage_Buffer(
        data: dstBase,
        height: vImagePixelCount(dstHeight),
        width: vImagePixelCount(dstWidth),
        rowBytes: dstRowBytes
      )
      return vImageScale_ARGB8888(
        &srcBuffer,
        &dstBuffer,
        nil,
        vImage_Flags(kvImageNoFlags)
      )
    }

    guard scaleError == kvImageNoError else { return nil }
    return (outData, dstWidth, dstHeight, dstRowBytes)
  }

  private func recordPreviewFpsTick(nowSec: CFTimeInterval) -> Double {
    if fpsWindowStartTime == 0 {
      fpsWindowStartTime = nowSec
      fpsFrameCount = 1
      return currentPreviewFps
    }
    fpsFrameCount += 1
    let elapsed = nowSec - fpsWindowStartTime
    if elapsed >= 1.0 {
      currentPreviewFps = Double(fpsFrameCount) / elapsed
      fpsFrameCount = 0
      fpsWindowStartTime = nowSec
    }
    return currentPreviewFps
  }

  // MARK: - Concurrent Full-Res Still Capture

  private func handleCapturePhoto(result: @escaping FlutterResult) {
    sessionQueue.async { [weak self] in
      guard let self = self else { return }

      guard let session = self.captureSession,
            session.isRunning,
            let pOutput = self.photoOutput else {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "NOT_INITIALIZED",
              message: "Camera is not initialized.",
              details: nil
            )
          )
        }
        return
      }

      if self.isCapturingPhoto {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "CAPTURE_IN_PROGRESS",
              message: "A photo capture is already in progress.",
              details: nil
            )
          )
        }
        return
      }

      self.isCapturingPhoto = true
      self.pendingCaptureResult = result
      self.captureStartTime = CFAbsoluteTimeGetCurrent()

      let settings = AVCapturePhotoSettings(format: [
        AVVideoCodecKey: AVVideoCodecType.jpeg,
      ])

      if pOutput.supportedFlashModes.contains(.off) {
        settings.flashMode = .off
      }

      if #available(iOS 16.0, *) {
        if let maxDims = self.configuredMaxPhotoDimensions {
          settings.maxPhotoDimensions = maxDims
        }
      } else {
        settings.isHighResolutionPhotoEnabled = true
      }

      settings.photoQualityPrioritization = self.clampedPhotoQualityPrioritization(
        desired: .balanced,
        maximum: pOutput.maxPhotoQualityPrioritization
      )

      if let photoConnection = pOutput.connection(with: .video) {
        self.applyPortraitOrientation(to: photoConnection)
      }

      pOutput.capturePhoto(with: settings, delegate: self)
    }
  }

  private func clampedPhotoQualityPrioritization(
    desired: AVCapturePhotoOutput.QualityPrioritization,
    maximum: AVCapturePhotoOutput.QualityPrioritization
  ) -> AVCapturePhotoOutput.QualityPrioritization {
    return desired.rawValue <= maximum.rawValue ? desired : maximum
  }

  func photoOutput(
    _ output: AVCapturePhotoOutput,
    didFinishProcessingPhoto photo: AVCapturePhoto,
    error: Error?
  ) {
    sessionQueue.async { [weak self] in
      guard let self = self else { return }
      let callback = self.pendingCaptureResult
      let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - self.captureStartTime) * 1000.0).rounded())
      self.pendingCaptureResult = nil
      self.isCapturingPhoto = false

      guard let result = callback else { return }

      if let error = error {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "CAPTURE_FAILED",
              message: "Photo capture failed: \(error.localizedDescription)",
              details: nil
            )
          )
        }
        return
      }

      guard let jpegData = photo.fileDataRepresentation() else {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "CAPTURE_FAILED",
              message: "AVCapturePhoto produced no JPEG data.",
              details: nil
            )
          )
        }
        return
      }

      let fileName = "manetho_\(Int64(Date().timeIntervalSince1970 * 1000.0)).jpg"
      let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)

      do {
        try jpegData.write(to: fileURL, options: .atomic)
        let (uprightW, uprightH) = self.readExifOrientedDimensions(from: jpegData)
        let response: [String: Any] = [
          "path": fileURL.path,
          "width": uprightW,
          "height": uprightH,
          "fileSizeBytes": jpegData.count,
          "captureTimeMs": max(0, elapsedMs),
        ]
        DispatchQueue.main.async {
          result(response)
        }
      } catch {
        try? FileManager.default.removeItem(at: fileURL)
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "CAPTURE_FAILED",
              message: "Failed to save captured JPEG: \(error.localizedDescription)",
              details: nil
            )
          )
        }
      }
    }
  }

  /// Reads JPEG pixel dimensions and EXIF orientation via ImageIO headers
  /// without decoding the full bitmap into memory.
  private func readExifOrientedDimensions(from jpegData: Data) -> (Int, Int) {
    guard let source = CGImageSourceCreateWithData(jpegData as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    else {
      return (0, 0)
    }

    var width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
    var height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
    let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1

    // EXIF orientations 5, 6, 7, 8 represent 90°/270° rotated or transposed images.
    if orientation == 5 || orientation == 6 || orientation == 7 || orientation == 8 {
      swap(&width, &height)
    }
    return (width, height)
  }

  // MARK: - Focus, Pause & Dispose

  private func handleFocusAt(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    let args = call.arguments as? [String: Any]
    let x = min(1.0, max(0.0, (args?["x"] as? NSNumber)?.doubleValue ?? 0.5))
    let y = min(1.0, max(0.0, (args?["y"] as? NSNumber)?.doubleValue ?? 0.5))

    // Map portrait preview coordinates (0..1, 0..1) to native landscape sensor space.
    let sensorPoint = CGPoint(x: y, y: 1.0 - x)

    sessionQueue.async { [weak self] in
      guard let self = self, let device = self.videoDevice else {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "NOT_INITIALIZED",
              message: "Camera is not initialized.",
              details: nil
            )
          )
        }
        return
      }

      do {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }

        if device.isFocusPointOfInterestSupported {
          device.focusPointOfInterest = sensorPoint
          if device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
          } else if device.isFocusModeSupported(.autoFocus) {
            device.focusMode = .autoFocus
          }
        }
        if device.isExposurePointOfInterestSupported {
          device.exposurePointOfInterest = sensorPoint
          if device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
          }
        }
      } catch {
        // Best-effort metering.
      }

      DispatchQueue.main.async {
        result(nil)
      }
    }
  }

  private func handleSetAnalysisPaused(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    let args = call.arguments as? [String: Any]
    let paused = (args?["paused"] as? Bool) ?? false
    stateLock.lock()
    analysisPaused = paused
    stateLock.unlock()
    result(nil)
  }

  private func handleDispose(result: @escaping FlutterResult) {
    sessionQueue.async { [weak self] in
      self?.teardownSessionLocked()
      DispatchQueue.main.async {
        result(nil)
      }
    }
  }

  private func teardownSessionLocked() {
    stateLock.lock()
    analysisPaused = true
    isDispatchingFrame = false
    let oldTexId = registeredTextureId
    registeredTextureId = nil
    stateLock.unlock()

    if let pending = pendingCaptureResult {
      pendingCaptureResult = nil
      isCapturingPhoto = false
      DispatchQueue.main.async {
        pending(
          FlutterError(
            code: "CAPTURE_FAILED",
            message: "Camera session disposed before capture completed.",
            details: nil
          )
        )
      }
    }

    videoOutput?.setSampleBufferDelegate(nil, queue: nil)
    if let session = captureSession, session.isRunning {
      session.stopRunning()
    }
    captureSession = nil
    videoDevice = nil
    videoOutput = nil
    photoOutput = nil
    configuredMaxPhotoDimensions = nil

    pixelBufferLock.lock()
    latestPixelBuffer = nil
    pixelBufferLock.unlock()

    if let texId = oldTexId {
      DispatchQueue.main.async { [weak self] in
        self?.textureRegistry.unregisterTexture(texId)
      }
    }
  }
}
