# Manetho Capture — Engineering Log

Standalone Flutter camera quality gate for photographing carved stone inscriptions and embossed metallic coins in pure Dart (`camera` + `sensors_plus`, no OpenCV/TFLite).

Demo recording (iPhone 16 Pro Max hardware run): [demo_capture.mp4](demo_capture.mp4)

---

## 1. What We Tried (In Order)

1. **Scope & platform constraints first**
   - Locked dependencies to `camera: ^0.11.0` and `sensors_plus: ^6.1.1` (`6.x` chosen over `7.x` to avoid AGP 8.12 / Kotlin 2.2 requirements).
   - Scoped to 4 prioritized rules (`Glare` > `TooDark` > `Tilt` > `Blurry`), `ResolutionPreset.medium`, Wall/Flat capture modes, hard-blocked shutter (no override), and a toggleable Debug Calibration HUD.
   - Deferred gyroscope / inter-frame motion gating to keep the v1 pipeline small and easy to calibrate live.
2. **Pure-Dart quality engine + persistent worker isolate**
   - Built `LumaExtractor` to copy only a 1:1 native-resolution centered square ROI (`<= 240×240`) and a strided coarse grid synchronously inside `startImageStream`, handling row-stride padding (`bytesPerRow`) for both Android YUV420 and iOS BGRA8888 (`B,G,R,A` → Rec. 709 integer luma).
   - Added a `[16, 235] → [0, 255]` limited-range YUV LUT with automatic full-range session latching when `>= 0.5%` of coarse pixels fall outside `[11, 244]`.
   - Built `QualityGatePipeline` with priority-ordered evaluation, per-rule recovery hysteresis (`10%`), and 3-frame consecutive pass debounce, executed inside a single persistent `Isolate` (`TransferableTypedData`, single-in-flight drop-frame backpressure).
   - Verified with 21 pure-Dart unit tests (`luma_extractor_test.dart`, `quality_rules_test.dart`, `quality_gate_pipeline_test.dart`, `analysis_worker_test.dart`).
3. **Pre-hardware calibration adjustments**
   - Raised default `GlareRule.maxGlareRatio` from `0.04` to `0.08` so normal specular highlights on metallic coins don't reject good frames.
   - Exposed both `rawSharpness` (raw Laplacian variance) and `normalizedSharpness` alongside `roiMeanLuma` on `QualityEvaluation` so dim-light brightness gain (`(128 / max(mean, 32))^2`) could be audited against ISO grain on real hardware.
4. **Gravity-vector `TiltTracker` + `CameraSessionController` + Capture UI**
   - Implemented gimbal-lock-free tilt via `atan2(hypot(perp), aligned)` directly on an EMA-smoothed 3D gravity vector (`Flat` target `(0, 0, +1)` for coins, `Wall` target `(0, +1, 0)` for vertical stelae), with linear-acceleration damping and sensor-unavailable fallback (7 unit tests).
   - Implemented `CameraSessionController` with portrait lock, `enableAudio: false`, `FlashMode.off`, 180 ms analysis throttle, tap-to-focus (`try/catch`), serialized lifecycle teardown/re-init, and deadlock-safe `stopImageStream() → settle delay → takePicture()`.
   - Built `CaptureScreen` (aspect-matched `CameraPreview` + 1:1 aligned ROI reticle and 2D spirit-level bubble, single top guidance pill, Wall/Flat toggle, hard-blocked Capture button, live Debug Calibration HUD, and pinch-to-zoom `CapturedPreviewScreen`) + 3 widget tests.
5. **Real-hardware release testing & lifecycle fix**
   - Built and tested release builds on iPhone 16 Pro Max (iOS 26.6.1) and an Android phone; hit and fixed an iOS `AppLifecycleState.inactive` `CameraPreview` disposal crash.

---

## 2. Device Measurements (Release Builds)

### Stream Performance & Luma Pipeline

| Device | Format | Stream FPS | Isolate Eval Time | Raw Y Range | Range Mode | Thermal / Stability |
| --- | --- | --- | --- | --- | --- | --- |
| iPhone 16 Pro Max (iOS 26.6.1) | `BGRA8888` | `29.9 FPS` bright; `23.9–24.2 FPS` indoor (iOS AE auto-FPS) | `0.17–1.6 ms` (occasional ~`3.2 ms` spike) | `0..255` | `FULL 0-255` | No throttling or UI stutter; repeated Capture → Zoom → Retake deadlock-free |
| Android phone (release APK, sanity check) | `YUV420` | `29.3 FPS` | `3.01 ms` | `3..255` | Auto-latched `FULL 0-255` | Smooth preview; Capture → Retake clean |

### Real-Surface Rule Behavior

| Test Case | Mode | Observed Metrics | Gate Result |
| --- | --- | --- | --- |
| Embossed metallic coin, too close / out of focus | `Flat` | `RawSharp 11–26`, `NormSharp 15–22` | Blocked (`Blurry`) |
| Embossed metallic coin, focused at ~15 cm | `Flat` | `Tilt 3.9–6.2°`, `RawSharp 290–419`, `NormSharp 275–385` | Passed after 3 frames; sharp photo captured |
| Upright keyboard, tilted | `Wall` | `Tilt > 10°` | Blocked (`Tilt`) |
| Upright keyboard, straight | `Wall` | `Tilt 3.4–7.4°`, `RawSharp 415–1798`, `NormSharp 586–3139` | Passed; crisp capture |
| Covered / dark lens | `Flat` | `Luma 2.6`, `RawSharp 1.5`, `NormSharp 24.2` | Blocked (`TooDark` priority; even with dark gain, `NormSharp` stayed well below `80`) |
| Horizontal pan across upright keyboard | `Wall` | `RawSharp ~823`, `NormSharp ~899` | **False pass** — visibly blurred horizontally |
| Pointed directly at ceiling LED fixture | `Flat` / `Wall` | `Glare 2.5%` (iPhone), `5.4%` (Android) | **False pass** — AE darkened surround, keeping whole-ROI glare `< 8%` |

---

## 3. What Broke or Surprised Us

- **iOS `inactive` lifecycle crash on screenshot / app-switch (fixed):**
  - Taking a screenshot on iOS fires `AppLifecycleState.inactive`. Originally, `_teardownCameraOnly()` disposed `CameraController` while `state` was still `streaming`, letting a rebuild call `CameraPreview` → `buildPreview()` on a disposed controller (`CameraException(Disposed CameraController)`).
  - **Fix:** Transition `state` to `CameraSessionState.uninitialized` *before* calling `_teardownCameraOnly()`, and guard `CameraPreview` in `CaptureScreen` whenever `state` is `uninitialized`, `initializing`, or `captured` (so taking a screenshot while on `CapturedPreviewScreen` cannot hit the same race on the underlying route).
- **Directional motion blur bypassed isotropic Laplacian:**
  - Panning horizontally across the keyboard smeared horizontal detail visibly, but high vertical contrast between key rows kept the 4-neighbor isotropic Laplacian around `823` (`NormSharp ~899`), allowing `BlurryRule` to pass during motion.
- **Camera Auto-Exposure masked localized glare:**
  - Aiming straight at a bright ceiling LED drove AE down hard on the surrounding ceiling, so only `2.5%` (iPhone) / `5.4%` (Android) of the center ROI clipped `>= 245` — below the `8%` whole-ROI threshold even though the light source was blown out.
- **iOS 26 / CocoaPods setup friction:**
  - Needed `pod install` and building via `Runner.xcworkspace` to resolve `camera_avfoundation`, plus enabling Developer Mode and Xcode DDI on iOS 26.
- **Android range auto-latch behaved as designed:**
  - The test Android device emitted full-range YUV (`3..255`) and auto-latched out of the `[16, 235]` LUT on frame 1. A genuinely studio-swing `[16, 235]` Android device has only been verified in unit tests so far.

---

## 4. Decisions & Trade-offs

- **Portrait orientation lock:** Makes gravity target vectors trivial (`+Z` for Flat, `+Y` for Wall) and guarantees 1:1 preview-to-ROI reticle mapping via a single inverted aspect ratio. Trade-off: wide horizontal wall inscriptions cannot be shot in landscape.
- **`ResolutionPreset.medium` vs. full-resolution stills:** Flutter's `camera` plugin ties `startImageStream` and `takePicture()` to the same preset. Keeping `medium` keeps stream frame copies tiny (~640×480) for ~30 FPS pure-Dart evaluation with no heat, at the cost of lower-resolution saved JPEGs unsuitable for archival epigraphy without a native dual-stream split.
- **Skipping `permission_handler`:** Keeps `pubspec.yaml` minimal (`camera` + `sensors_plus` only) and relies on the native permission prompts triggered by `CameraController.initialize()`. Trade-off: no direct "Open App Settings" button if the user permanently denies camera access.
- **Whole-ROI glare % & isotropic 4-neighbor Laplacian:** Keeps isolate work around `0.2–3.0 ms` in pure Dart and gives simple single-number thresholds for live calibration sliders, at the cost of missing localized AE-masked specular hotspots and 1D directional motion blur.
- **Deferring gyro / motion gate in v1:** Kept implementation and calibration inside the 3-hour budget, directly exposing the horizontal-pan false pass during hardware testing.

---

## 5. Concrete Next Steps

1. **4×4 tile hotspot glare check:** Partition the center ROI into a 4×4 grid (16 tiles) in `FrameContext` and fail `GlareRule` if either whole-ROI glare exceeds `maxGlareRatio` *or* any single tile exceeds a localized hotspot threshold (e.g., `>= 20–25%` clipped pixels inside that tile). This catches bright reflections on a coin face or glass case even when camera AE darkens the rest of the frame.
2. **Motion / directional blur guard:**
   - Add a `gyroscopeEventStream` stability rule (block capture while angular speed `‖ω‖` exceeds a small rad/s threshold, reusing the same `sensors_plus` dependency), and/or
   - Replace or pair the isotropic Laplacian with directional Sobel/gradient energy (`min(Var(Gx), Var(Gy))`) so 1D panning blur cannot hide behind strong perpendicular edges.
3. **Dual-resolution native capture:** Replace Flutter's single-preset `camera` pipeline with a thin platform channel binding low-res `ImageAnalysis` / `AVCaptureVideoDataOutput` (~480p–720p) alongside full-sensor `ImageCapture` / `AVCapturePhotoOutput` (12MP+) so museum inscriptions are saved at archival resolution without raising stream CPU/thermal load.
4. **Field verification on low-contrast stone & limited-range Android:** Test on matte carved stone under dim museum raking light (to tune `minSharpness` against shallow relief) and on a studio-swing `[16, 235]` Android device to confirm the limited-range LUT end to end.

---

## 6. Dual-Resolution Native Spike

Demo recording (40s, iPhone 16 Pro Max dual-resolution run): [demo_dual_res.mp4](demo_dual_res.mp4)

Replaced `package:camera` with a thin custom platform channel + `FlutterTexture` camera layer in Kotlin (CameraX) and Swift (AVFoundation) so the pure-Dart quality gate keeps analyzing low-res frames (~640×480) while `capturePhoto` saves full-resolution stills (~12 MP) concurrently without stopping or restarting the session.

### What We Built
- **Contract & Dart layer (`885f9ab`, `b36fffc`):** `MethodChannel('com.manetho.capture/camera')` (`initialize`, `capturePhoto`, `focusAt`, `setAnalysisPaused`, `dispose`) + `EventChannel('com.manetho.capture/frames')` emitting throttled low-res packets with native `previewFps`. Removed `package:camera` (leaving `sensors_plus: ^6.1.1` as the only external dependency), wired `CaptureScreen` to `RotatedBox` + `Texture(textureId: ...)` inside exact `AspectRatio`, added separate `Preview FPS` and `Analysis FPS` to the Debug HUD, and displayed EXIF-oriented `W × H` / MP / file size / capture ms on `CapturedPreviewScreen`. All existing `lib/core/quality/` rules, isolate worker, and `TiltTracker` logic remained unchanged.
- **Android (`dfd8247`):** `ManethoCameraPlugin.kt` + `MainActivity.kt` using CameraX (`Preview` on `SurfaceProducer` with `handlesCropAndRotation()`, 4:3 `640×480` `ImageAnalysis` with `STRATEGY_KEEP_ONLY_LATEST` and `finally { imageProxy.close() }`, concurrent 4:3 `HIGHEST_AVAILABLE_STRATEGY` `ImageCapture`, `BitmapFactory(inJustDecodeBounds)` + `ExifInterface` dimensions, runtime `CAMERA` permission).
- **iOS (`47d9e35`, `9f8d940`):** `ManethoCameraPlugin.swift` registered via `FlutterImplicitEngineDelegate` in `AppDelegate.swift` (`AVCaptureSession.Preset.photo`, upright portrait `FlutterTexture`, `vImageScale_ARGB8888` downscale to `<= 640px` BGRA8888 using `CVPixelBufferGetBytesPerRow` with `.readOnly` lock/`defer` unlock, concurrent iOS 16+ `maxPhotoDimensions` 12 MP JPEG capture, `CGImageSource` EXIF dimensions, portrait-to-sensor `focusAt` mapping).

### What Broke & Was Caught
- **iOS texture registration off main thread (caught in code review before hardware run):** `textureRegistry.register(self)` was initially called on `sessionQueue` while `unregisterTexture` dispatched to `DispatchQueue.main`. Fixed by wrapping `textureRegistry.register(self)` in `DispatchQueue.main.sync` so all texture lifecycle calls stay on the main thread.
- **iOS gate stuck on `"Analyzing frame..."` (found on iPhone 16 Pro Max, fixed in `9f8d940`):** `handleInitialize` set `analysisPaused = false`, then `startSessionOnQueue` called `teardownSessionLocked()` which set `analysisPaused = true` and never cleared it before `session.startRunning()`, causing `captureOutput` to drop every frame. Fixed by resetting `analysisPaused = false` and `isDispatchingFrame = false` under `stateLock` right before `session.startRunning()`, and retaining `methodChannel`/`eventChannel` on the plugin instance.

### Hardware Verification (Release Builds)

| Metric | iPhone 16 Pro Max (iOS 26.6.1, Flat mode on embossed coin) |
| --- | --- |
| Saved still photo | `3024 × 4032` (`12.2 MP`), JPEG `3.27–3.42 MB`, concurrent capture `470–481 ms` (sharp on pinch-to-zoom) |
| Preview / Analysis FPS | `Preview FPS: 30.0` (`28.4–30.1`); `Analysis FPS: 5.0` (`4.7–5.8` at 180 ms throttle) |
| Isolate eval time | `0.36–1.26 ms` |
| Gate behavior on low-res stream | Close/out-of-focus: `RawSharp 3.5–6.6` (`NormSharp 3.3–5.6`) → blocked (`Blurry`); tilted `12.7°` → blocked (`Tilt`); level & focused (`4.8–6.0°`, `RawSharp 480–528`, `NormSharp 407–454`) → passed after 3 frames and captured without stopping stream |
| Retake & lifecycle | Instant Retake (`setAnalysisPaused(false)`); iOS screenshot on `CapturedPreviewScreen` caused zero crashes |

- **Android status:** `ManethoCameraPlugin.kt` compiles cleanly into a release APK (`build/app/outputs/flutter-apk/app-release.apk`, `46.2 MB`), but no physical Android device was available during this spike for live hardware measurements — on-device Android verification remains pending.
