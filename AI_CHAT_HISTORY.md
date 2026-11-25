# AI Chat History

Complete unedited prompts and assistant responses from the build and calibration session.

---
## Prompt 1 (2026-11-25T17:19:33Z)

I'm building a Flutter camera quality gate for photographing carved stone inscriptions in museums (testing on coins and embossed surfaces on real Android and iOS devices).

Constraints:
- Pure Dart math over raw camera frames (`camera` package) + `sensors_plus` for tilt. No OpenCV or TFLite.
- Must stay smooth (~30 FPS preview) without jank or overheating.
- Easy to add/reorder/change a rule later.

Before writing code, propose a lean folder structure, minimal pubspec.yaml, and call out the real Android/iOS camera stream and sensor edge cases we need to handle (YUV420 vs BGRA8888 stride padding, limited-range YUV, gimbal lock when pointing straight down at a coin, and safe takePicture while streaming). Wait for my go-ahead before generating files.

### Assistant Response

Here is a lean, pure-Dart architecture plan for the museum inscription / coin camera quality gate. No files have been created yet.

---

### 1. Lean Folder Structure

```text
lib/
├── main.dart
├── app.dart
├── core/
│   ├── camera/
│   │   ├── camera_platform_config.dart    # FormatGroup, ResolutionPreset, sensor orientation helpers
│   │   ├── frame_extractor.dart           # Sync UI-thread ROI + coarse luma copy (YUV420 & BGRA8888)
│   │   └── camera_session_controller.dart # Lifecycle, stream throttle, safe stop → takePicture → resume
│   ├── sensors/
│   │   ├── orientation_state.dart         # CaptureMode (topDown / verticalWall), tilt deg, 2D level vector
│   │   └── tilt_tracker.dart              # Gravity-vector tilt math (no Euler gimbal lock) + LPF + shake
│   └── quality/
│       ├── analysis_worker.dart           # Single persistent Isolate + TransferableTypedData bridge
│       ├── frame_context.dart             # Canonical luma ROI/grid + lazy cached metrics (histogram, etc.)
│       ├── quality_rule.dart              # QualityRule interface, RuleResult, RuleStatus
│       ├── quality_gate_pipeline.dart     # Ordered rule runner + hysteresis/debounce stabilizer
│       ├── quality_gate_config.dart       # Single file to add, reorder, disable, or tune rules
│       └── rules/
│           ├── tilt_rule.dart             # Plane parallelism (flat over coin or upright facing wall)
│           ├── stability_rule.dart        # Gyro/accel tremor + coarse inter-frame luma delta
│           ├── exposure_rule.dart         # Under/over-exposure via luma percentiles
│           ├── glare_rule.dart            # Blown specular highlight ratio (coins, glass, marble)
│           └── sharpness_rule.dart        # Brightness-normalized center-ROI Laplacian / Tenengrad
└── features/
    └── capture/
        ├── capture_view_model.dart        # Connects camera, tilt, and worker via ValueNotifiers
        ├── capture_screen.dart            # CameraPreview, mode toggle, gated shutter button
        └── widgets/
            ├── alignment_reticle.dart     # Center ROI guide + 2D spirit-level bubble
            ├── guidance_banner.dart       # Shows highest-priority failing rule prompt
            └── debug_metrics_overlay.dart # Toggleable HUD (live scores, ms/frame, raw min/max Y)

test/
└── quality/
    ├── frame_extractor_test.dart          # Stride padding, limited-range YUV LUT, BGRA byte order
    ├── tilt_tracker_test.dart             # Nadir 0°..360° yaw invariance, upside-down rejection
    ├── quality_gate_pipeline_test.dart    # Ordering, hysteresis, synthetic blur/dark/glare frames
    └── rules/                             # Pure-Dart unit tests per rule (runs without a device)
```

#### How Rules Stay Easy to Add, Reorder, and Tune
- **Single-list order = priority:** `quality_gate_config.dart` holds an ordered `List<QualityRule>` (e.g. `[TiltRule, StabilityRule, ExposureRule, GlareRule, SharpnessRule]`). Reordering the list immediately changes both evaluation order and which failing rule drives the top coaching banner.
- **Lazy shared features on `FrameContext`:** Shared primitives (256-bin luma histogram, mean intensity, inter-frame diff) are computed on first access and cached per frame. Adding a new rule (e.g., `ReliefContrastRule` or `FramingMarginRule`) means writing one class extending `QualityRule` and inserting one line in `quality_gate_config.dart`—no changes to the isolate plumbing.
- **Built-in hysteresis:** `QualityGatePipeline` wraps rule outcomes in a small stabilizer (separate enter/exit thresholds + requiring `K` consecutive passing frames, e.g., 3 frames ≈ 0.5 s) so the shutter button doesn't flicker around borderline lighting or focus.

---

### 2. Minimal `pubspec.yaml`

```yaml
name: inscription_quality_gate
description: Pure-Dart camera quality gate for carved stone inscriptions and coins.
publish_to: none
version: 0.1.0+1

environment:
  sdk: ">=3.6.0 <4.0.0"
  flutter: ">=3.27.0"

dependencies:
  flutter:
    sdk: flutter
  camera: ^0.11.3        # Uses camera_android_camerax on Android & AVFoundation on iOS
  sensors_plus: ^7.1.1   # Use ^6.1.1 if your Android project is below AGP 8.12 / Kotlin 2.2

dev_dependencies:
  flutter_test:
    sdk: flutter
  flutter_lints: ^5.0.0
```

**Platform configuration notes (required on real devices):**
- **iOS (`Info.plist`):** Add `NSCameraUsageDescription` and `NSMotionUsageDescription` (required by `sensors_plus` 7.x). Pass `enableAudio: false` to `CameraController` so iOS never crashes looking for `NSMicrophoneUsageDescription` and Android never prompts for mic access.
- **Android (`build.gradle`):** `minSdk >= 21` (CameraX minimum; `23+` recommended).
- **Optional later:** `path_provider` / `gal` only if you want captures persisted outside `takePicture()`'s temp `XFile`.

---

### 3. Keeping Preview Smooth (~30 FPS) Without Jank or Overheating

1. **Decouple preview FPS from analysis FPS:** Native preview renders directly to the GPU texture at ~30 FPS. Throttle analysis to **4–5 Hz** (200–250 ms cooldown) plus a strict single-in-flight drop flag (`_isAnalyzing`). When busy or cooling down, return from `startImageStream` immediately with zero copies.
2. **Synchronous minimal copy → persistent worker `Isolate`:**
   - Native `CameraImage` buffers are recycled as soon as the stream callback returns, so never pass `CameraImage` across an isolate or read it asynchronously.
   - Copying a full 1080p iOS BGRA frame is ~8.3 MB/frame. Instead, extract **two small grayscale (`Uint8List`) slices** synchronously inside the callback (< 0.5 ms):
     - **1:1 native-resolution center ROI** (e.g., `240×240` = 57.6 KB) for sharpness. **Never downsample before focus math**—downsampling aliases away subtle blur on fine coin/carving edges.
     - **Strided coarse full-frame luma grid** (e.g., stepping by 4–8 px to ~`160×120` = 19.2 KB) for exposure, glare, and inter-frame motion.
   - Send those ~77 KB via `TransferableTypedData.fromList(...)` to **one long-lived worker `Isolate`** (never `Isolate.run` per frame) that reuses pre-allocated `Int32List`/`Uint8List` scratch buffers to eliminate GC pauses.
3. **Integer math in hot loops:** Fixed-point BGRA→luma (`(54 * r + 183 * g + 19 * b) >> 8` for Rec. 709) and integer Laplacian/Sobel stencils with zero per-pixel `double` boxing.
4. **Thermal hygiene:** Set `sensors_plus` to `SensorInterval.uiInterval` (~60 ms) or `gameInterval` (~20 ms)—never `fastestInterval`. Stop stream + sensors immediately on `AppLifecycleState.inactive` / `paused`.

---

### 4. Real Android & iOS Camera Stream & Sensor Edge Cases

#### A. YUV420 (Android) vs BGRA8888 (iOS) — Stride Padding & Plane Layout
- **Explicit format per platform:** Initialize `CameraController` with `Platform.isIOS ? ImageFormatGroup.bgra8888 : ImageFormatGroup.yuv420`.
- **Row stride padding (`bytesPerRow`):** Both Android `YUV_420_888` (Qualcomm/Exynos/MediaTek alignment) and iOS `IOSurface`-backed `32BGRA` pad rows to 16/32/64-byte boundaries, so `bytesPerRow > width` (Android Y) and `bytesPerRow > width * 4` (iOS BGRA). Indexing `y * width + x` produces sheared rows, corrupts vertical Laplacian neighbors, and pulls padding bytes into histograms.
  - **Android Plane 0 (Y):** `offset = y * rowStride + x * pixelStride` (use `plane.bytesPerPixel ?? 1`, never hardcode `1`). Ignore planes 1 & 2 (`U`/`V`) completely—luma alone is sufficient for all five rules, and skipping chroma avoids Android `YUV_420_888` vs `NV21` interleaved UV quirks and cuts memory reads in half.
  - **iOS Plane 0 (BGRA8888):** `offset = y * rowStride + x * 4` with byte order **`B, G, R, A`** (not RGBA).
- **Sensor orientation vs screen portrait:** Raw stream frames usually arrive in native landscape sensor orientation (`width > height`). Keeping the sharpness ROI a **centered square** around `(width / 2, height / 2)` makes it rotation-invariant; any future directional reticle mapping must account for `CameraDescription.sensorOrientation` and `CameraPreview` `BoxFit.cover` cropping.

#### B. Limited-Range (Video Swing) YUV vs Full-Range Luma
- **The mismatch:** Android `YUV_420_888` commonly delivers BT.601/BT.709 **limited-range luma `[16, 235]`**, while iOS `BGRA8888` converts to **full-range `[0, 255]`**. Worse, some Android ISPs output full-range `[0, 255]`, and Flutter's `CameraImage` does not expose Android's `DataSpace` range metadata.
- **Failure modes if unhandled:**
  - A glare rule checking `Y >= 248` never fires on a limited-range Android phone whose clipped specular reflections cap at `235`.
  - Crushed-shadow checks (`Y <= 10`) never fire when black is `16`.
  - Raw Laplacian variance drops by `(219 / 255)^2 ≈ 26%` on limited-range devices relative to full-range devices.
- **Mitigation:**
  - Normalize Android Y samples through a 256-entry `Uint8List` LUT mapping `[16, 235] → [0, 255]` clamped.
  - Add a **session auto-detect fallback**: if a frame ever has > 0.5% of pixels below `10` or above `245` (ignoring isolated hot/dead pixels), switch the session LUT to identity `[0, 255]` so full-range Android phones aren't over-stretched.

#### C. Gimbal Lock When Pointing Straight Down at a Coin (and Sensor Noise)
- **Why Euler pitch/roll fails:**
  - Decomposing gravity into Euler yaw/pitch/roll hits a singularity at ±90° pitch (pointing straight down at a coin or straight up) where yaw spins erratically from sensor noise, and naive `atan2(ax, az)` breaks when switching to an upright vertical museum wall (`az ≈ 0`).
  - Furthermore, rotating the phone around the vertical axis while pointing down at a coin shouldn't penalize tilt at all.
- **Gimbal-lock-free vector math:**
  - Never compute Euler angles. Track the low-pass filtered unit gravity vector $\hat{g} = (g_x, g_y, g_z)$ directly (`sensors_plus` normalizes both Android and iOS to m/s² where screen-up flat is `(0, 0, +9.81)`).
  - **Top-down mode (coins / tabletop / floor slabs):** target is $\hat{t} = (0, 0, +1)$. Compute tilt angle with:
    $$\theta_{\text{topDown}} = \operatorname{atan2}\!\left(\sqrt{g_x^2 + g_y^2},\; g_z\right)$$
    Unlike `acos(gz)` (which loses precision near 0°), `atan2` is smooth down to `0.00°`, completely invariant to compass/yaw rotation around the coin, and returns 180° (fails) if the phone is inverted.
  - **2D spirit-level bubble:** Feed `(g_x, g_y)` directly as the normalized 2D bubble offset—smoothly approaches `(0, 0)` with zero singularity.
  - **Vertical wall mode (standing stele / inscription):** optical axis perpendicular to gravity means $g_z = 0$, so tilt-from-plumb is simply $|\operatorname{atan2}(g_z, \sqrt{g_x^2 + g_y^2})|$ (works identically in portrait and landscape).
  - **Linear acceleration rejection:** Because `accelerometerEventStream` includes hand motion ($\mathbf{a} = \mathbf{g} + \mathbf{a}_{\text{linear}}$), gate or down-weight updates when `|‖a‖ - 9.81| > threshold`, fuse optionally with `gyroscopeEventStream` (complementary filter), and feed gyro angular velocity magnitude into `StabilityRule`.

#### D. Safe `takePicture()` While Streaming (CameraX & AVFoundation)
- **The hazard:** Calling `takePicture()` while `startImageStream()` is active frequently deadlocks, hangs, or throws `CameraException` on Android `camera_android_camerax` (surface contention between `ImageAnalysis` and `ImageCapture`, especially on `LEGACY`/`LIMITED` hardware-level devices) and causes capture races on iOS.
- **Safe capture state machine (`idle → streaming → stopping → capturing → resuming`):**
  1. Reject double-taps immediately with an explicit capture lock.
  2. Set `_acceptingFrames = false` first so any in-flight native frame queued on the Dart event loop is discarded as a no-op.
  3. If `controller.value.isStreamingImages`, `await controller.stopImageStream()`, followed by a brief settling yield (~80–100 ms on Android) so CameraX cleanly releases `ImageAnalysis` buffers before `ImageCapture` binds/captures.
  4. Wrap `takePicture()` in `try / finally`, and only restart `startImageStream()` when the user returns to live preview and the widget is still `mounted` and `AppLifecycleState.resumed`.
  5. Handle `AppLifecycleState.inactive` / `paused` by tearing down the stream + sensor listeners cleanly and re-initializing on `resumed` to avoid frozen previews on resume.

#### E. Three Additional Museum / Coin Gotchas Worth Building In From Day 1
- **Brightness-normalized sharpness:** Raw Laplacian variance scales with mean brightness squared ($\text{Var}(\nabla^2(kI)) = k^2\,\text{Var}(\nabla^2 I)$). Normalizing by `(meanLuma + eps)^2` prevents dark basalt inscriptions in dim museums from failing sharpness while bright silver coins pass too easily.
- **Force `FlashMode.off` on init:** Museums prohibit flash, and flash ruins coins with specular blowout (`try/catch` for cameras without flash).
- **`ResolutionPreset` + coin minimum focus distance:** In Flutter's `camera` plugin, `ResolutionPreset` affects both stream size and still capture (`ResolutionPreset.high` or `veryHigh` is the sweet spot—`max` can push ~33 MB/frame BGRA buffers on 4K iOS sensors). Also, phone main lenses cannot focus closer than ~8–12 cm; supporting `setFocusPoint` (tap-to-focus) and a small zoom control (`1.0x–2.0x`) lets you test small coins cleanly without hunting focus.

---

### Quick Questions Before I Generate Files
1. **Project location:** Should I create a fresh standalone subfolder/project (and where), or integrate into a specific path?
2. **Capture modes:** Do you want a quick toggle in the UI between **Top-down (coin / flat)** and **Vertical wall (stele)** right away?
3. **Shutter behavior:** Should failing rules **hard-block** the shutter button, or show a warning while allowing an optional **"capture anyway"** override (helpful during field testing)?

Give me the go-ahead (and any tweaks to the rule list or defaults), and I'll scaffold and verify the code.

---
## Prompt 2 (2026-11-25T17:24:03Z)

Good catch on the limited-range YUV LUT and the gravity-vector math for top-down mode.

Before we start coding, let's tighten the scope for the 3-hour timebox:
1. Create a fresh standalone Flutter project at `manetho_capture/` (Android + iOS).
2. Yes — include a simple Wall / Flat (top-down) mode toggle in the UI.
3. Hard-block the shutter button until all rules pass (no "capture anyway" override — the spec asks to enable capture only when the frame is good enough).
4. Keep `ResolutionPreset.medium` and stick to the 4 core rules in priority order (`Glare` > `TooDark` > `Tilt` > `Blurry`) without adding gyroscope/inter-frame motion yet, so the pipeline stays small and easy to modify live. Also include a Debug Calibration HUD with live sliders so I can tune thresholds directly on my Android and iPhone.
5. Use `sensors_plus: ^6.1.1` to avoid Android AGP/Kotlin version conflicts, and include `NSCameraUsageDescription` + `NSMotionUsageDescription` on iOS.
Let's build it step by step, starting with `pubspec.yaml` and the pure-Dart `quality/` layer + unit tests first.

### Assistant Response

Step 1 is complete: the standalone Flutter project is scaffolded at `manetho_capture/`, configured for Android + iOS, and the pure-Dart `quality/` engine + unit test suite pass cleanly.

### What Was Created

#### 1. Project Config & Permissions
- [pubspec.yaml](pubspec.yaml) — minimal dependencies (`camera: ^0.11.0` → resolved `0.11.4`, `sensors_plus: ^6.1.1` → resolved `6.1.2`).
- [Info.plist](ios/Runner/Info.plist) — added `NSCameraUsageDescription` and `NSMotionUsageDescription`.
- [AndroidManifest.xml](android/app/src/main/AndroidManifest.xml) — added `CAMERA` permission and camera hardware features.

#### 2. Pure-Dart `lib/core/quality/` Layer (zero Flutter/camera imports)
- [quality_models.dart](lib/core/quality/quality_models.dart) — `CaptureMode` (`wall` / `flat`), `YuvRangeMode`, `TiltSnapshot`, `LumaFrame`, `RuleResult`, `QualityEvaluation`.
- [luma_extractor.dart](lib/core/quality/luma_extractor.dart) — stride-safe YUV420 (`bytesPerRow` + `bytesPerPixel`) and iOS BGRA8888 (`B,G,R,A` → Rec. 709 integer luma) extractor producing a rotation-invariant 1:1 center square ROI + strided coarse grid, with studio-swing `[16, 235] → [0, 255]` LUT and auto full-range session latch.
- [frame_context.dart](lib/core/quality/frame_context.dart) — lazy cached ROI histogram, mean luma, clipped-highlight ratio, and brightness-normalized Laplacian variance.
- [quality_rule.dart](lib/core/quality/quality_rule.dart) — stateless rule interface + strict-fail / recovery-margin hysteresis helpers.
- Core 4 rules in priority order (`Glare` > `TooDark` > `Tilt` > `Blurry`):
  - [glare_rule.dart](lib/core/quality/rules/glare_rule.dart)
  - [too_dark_rule.dart](lib/core/quality/rules/too_dark_rule.dart)
  - [tilt_rule.dart](lib/core/quality/rules/tilt_rule.dart)
  - [blurry_rule.dart](lib/core/quality/rules/blurry_rule.dart)
- [quality_gate_config.dart](lib/core/quality/quality_gate_config.dart) — single place to reorder rules, add custom rules, or push live slider `QualityThresholds` via `copyWith`.
- [quality_gate_pipeline.dart](lib/core/quality/quality_gate_pipeline.dart) — runs all enabled rules every frame (for live HUD metrics), enforces priority-ordered `primaryFailure`, per-rule hysteresis, and K-frame consecutive pass debounce before setting `canCapture = true`.
- [analysis_worker.dart](lib/core/quality/analysis_worker.dart) — single persistent `Isolate` with `TransferableTypedData` handoff, strict single-in-flight drop-frame backpressure, and live `updateConfig` / `reset`.
- [quality.dart](lib/core/quality/quality.dart) — barrel export.

#### 3. Unit Tests (`test/quality/`)
- [luma_extractor_test.dart](test/quality/luma_extractor_test.dart) — YUV420 stride padding & `bytesPerPixel`, limited-range `[16, 235]` LUT + auto full-range latch, BGRA8888 stride padding & channel weights, landscape/portrait ROI symmetry.
- [quality_rules_test.dart](test/quality/quality_rules_test.dart) — studio-swing `Y=235` glare detection, dark/bright exposure, sensor-unready & Wall/Flat/inverted tilt checks, sharp vs blurred relief & dark-stone vs bright-coin brightness normalization.
- [quality_gate_pipeline_test.dart](test/quality/quality_gate_pipeline_test.dart) — `Glare > TooDark > Tilt > Blurry` priority, live reordering, custom rule injection, K-frame debounce + immediate hard-block on failure, hysteresis + reset on slider update.
- [analysis_worker_test.dart](test/quality/analysis_worker_test.dart) — end-to-end isolate execution, live `updateConfig`, single-in-flight frame dropping, clean dispose.

### Verification Run
- `cd manetho_capture && flutter analyze` → **No issues found**
- `cd manetho_capture && flutter test -r expanded` → **22/22 tests passed**

Ready for **Step 2**: `TiltTracker` (gravity-vector math + unit tests) and `CameraSessionController` (`ResolutionPreset.medium`, `enableAudio: false`, `FlashMode.off`, throttled stream, safe `stopImageStream → takePicture → resume`) + the Capture UI with Wall/Flat toggle, hard-blocked shutter, spirit-level reticle, and live Debug Calibration HUD sliders. Say the word to proceed.

---
## Prompt 3 (2026-11-25T17:33:19Z)

thx for response i will review nwo move project to other  folder in work desktop ..

### Assistant Response

Sounds good! Since `manetho_capture/` is completely self-contained, you can move the whole folder cleanly to your Desktop (just run `flutter pub get` once in the new location if needed).

Let me know whenever you're ready to continue with Step 2 (gravity-vector `TiltTracker`, safe `CameraSessionController`, and the Capture UI + Debug Calibration HUD).

---
## Prompt 4 (2026-11-25T17:33:56Z)

move it bcz i dont want u read current project

### Assistant Response

`/Users/mac/Desktop/manetho_capture` already exists (with its own `.git` repo, `LOG.md`, `lib/`, and `test/`), so I didn't overwrite it.

Where would you like me to move the new `manetho_capture/` folder?
1. Move to a new folder on Desktop (e.g., `/Users/mac/Desktop/manetho_capture_v2`), or
2. Replace `/Users/mac/Desktop/manetho_capture`?

---
## Prompt 5 (2026-11-25T17:34:28Z)

dont read current contexr project only our new project thx

### Assistant Response

Done — moved our new project to `/Users/mac/Desktop/manetho_capture_v2`. I'll only work inside `/Users/mac/Desktop/manetho_capture_v2` from here on and won't read or touch anything in the other workspace.

Let me know when you're ready for Step 2 (`TiltTracker`, `CameraSessionController`, and the Capture UI + Debug Calibration HUD).

---
## Prompt 6 (2026-11-25T17:37:47Z)

I reviewed the quality layer — the stride handling, studio-swing LUT, and isolate worker look clean, and the tests are easy to follow.

Two things I want to adjust/watch before moving on:
1. In `GlareRule`, `maxGlareRatio = 0.04` (4%) feels too strict for embossed metallic coins (normal edge reflections can easily hit 3–5%). Let's bump the default to `0.08` and make sure it's tunable via the HUD slider so I can calibrate on a real coin and under a lamp.
2. In `FrameContext.normalizedSharpness`, multiplying by `(128 / effectiveMean)^2` can amplify ISO grain up to 16x in dim lighting. `TooDarkRule` runs first which helps, so let's keep it for now, but expose both raw and normalized sharpness (or at least show `meanLuma` + `sharpness` side by side in the Debug HUD) so I can check if low-light noise causes false passes on a real phone.

With that tweak, go ahead with Step 2:
- `TiltTracker` (gravity-vector math for Wall & Flat modes, EMA smoothing, graceful fallback if sensor is unavailable) + unit tests.
- `CameraSessionController` (`ResolutionPreset.medium`, `enableAudio: false`, `FlashMode.off`, portrait lock, ~150-200ms throttle, lifecycle pause/resume, tap-to-focus wrapped in try/catch, and safe `stopImageStream -> takePicture -> resume`).
- Capture UI with center ROI reticle aligned to preview aspect ratio, single top guidance pill, Wall/Flat toggle, hard-blocked Capture button, post-capture preview screen (with captured metrics + Retake), and the toggleable Debug Calibration HUD (showing live Stream FPS, analysis ms, rawMinY/rawMaxY, luma, glare %, sharpness, tilt deg, plus live sliders).

Run `flutter analyze` and `flutter test` after finishing.

### Assistant Response

Step 2 is complete in `/Users/mac/Desktop/manetho_capture_v2`.

### Changes Summary

#### 1. Quality Layer Tweaks
- [glare_rule.dart](lib/core/quality/rules/glare_rule.dart) & [quality_gate_config.dart](lib/core/quality/quality_gate_config.dart) — bumped default `maxGlareRatio` to `0.08` (8%) for metallic coin edge reflections.
- [quality_models.dart](lib/core/quality/quality_models.dart) & [quality_gate_pipeline.dart](lib/core/quality/quality_gate_pipeline.dart) — exposed `rawSharpness` alongside `normalizedSharpness` and `roiMeanLuma` on `QualityEvaluation` so low-light ISO grain amplification is directly observable in the HUD.

#### 2. Gravity-Vector `TiltTracker` + Tests
- [tilt_tracker.dart](lib/core/sensors/tilt_tracker.dart) — gimbal-lock-free `TiltMath` (`atan2(hypot(ux, uy), uz)` for `flat`, `atan2(hypot(ux, uz), uy)` for `wall`), 3D EMA smoothing with linear-acceleration jerk damping, instant mode recompute, and graceful timeout/error fallback when the accelerometer is unavailable.
- [tilt_tracker_test.dart](test/sensors/tilt_tracker_test.dart) — verifies 0° nadir precision, 360° yaw invariance over a coin, 180° inversion rejection, Wall pitch/roll accuracy, jerk damping, mode switching, and sensor error/timeout fallback.

#### 3. Safe `CameraSessionController`
- [camera_session_controller.dart](lib/core/camera/camera_session_controller.dart) & [captured_artifact.dart](lib/core/camera/captured_artifact.dart):
  - `ResolutionPreset.medium`, `enableAudio: false`, `FlashMode.off`, portrait lock, explicit `bgra8888` (iOS) / `yuv420` (Android).
  - 180 ms analysis throttle + single-in-flight drop gate + rolling Stream FPS counter.
  - Serialized `AppLifecycleState` pause/resume teardown so rapid OS transitions don't race.
  - Tap-to-focus & exposure metering wrapped in isolated `try/catch` blocks.
  - Hard-gated capture flow: blocks unless `canCapture == true`, drops trailing stream callbacks, runs `stopImageStream()` → settle delay (`100 ms` Android / `30 ms` iOS) → `takePicture()`, pauses stream during review, and cleanly resumes on Retake.

#### 4. Capture UI, Preview & Live Debug Calibration HUD
- [capture_screen.dart](lib/features/capture/capture_screen.dart) — uncropped `AspectRatio` preview hosting tap-to-focus + pixel-aligned ROI reticle, single top guidance pill, Wall/Flat toggle, hard-blocked Capture button with debounce ring, and HUD toggle.
- [alignment_reticle.dart](lib/features/capture/widgets/alignment_reticle.dart) — exact square ROI brackets matching `LumaExtractor` + 2D spirit-level bubble + tap focus ring.
- [guidance_banner.dart](lib/features/capture/widgets/guidance_banner.dart) — top priority failure prompt (`Glare > TooDark > Tilt > Blurry`), stabilizing count, sensor fallback, or Ready state.
- [debug_calibration_hud.dart](lib/features/capture/widgets/debug_calibration_hud.dart) — live `FPS`, `Eval ms`, `RawY` + `LUT 16-235`/`FULL` badge, side-by-side `Luma`, `RawSharp`, `NormSharp`, `Glare`, `Tilt`, rule chips, and 4 live threshold sliders + Reset.
- [captured_preview_screen.dart](lib/features/capture/captured_preview_screen.dart) — pinch-to-zoom (`1x–6x`) review of the captured photo, snapshot metrics, and Retake.
- [app.dart](lib/app.dart) & [main.dart](lib/main.dart) — portrait lock and dark camera theme.
- [widget_test.dart](test/widget_test.dart) — widget tests for `GuidanceBanner`, `DebugCalibrationHud` sliders/reset, and `AlignmentReticle`.

### Verification Run
- `cd /Users/mac/Desktop/manetho_capture_v2 && flutter analyze` → **No issues found**
- `cd /Users/mac/Desktop/manetho_capture_v2 && flutter test -r expanded` → **31/31 tests passed**

*(Hardware camera stream, real-device FPS, sensor axes on physical Android/iOS, and `takePicture()` timing still need live verification on your Android phone and iPhone.)*

### Quick Field Calibration Checklist (Android + iPhone)
Run `cd /Users/mac/Desktop/manetho_capture_v2 && flutter run` and open the tune (`Icons.tune`) HUD:
1. Check `FPS` (~30) and `Eval` (< 3 ms) while moving over a coin in **Flat** mode.
2. Check `RawY` and the `LUT 16-235` / `FULL 0-255` badge on Android vs iPhone under a lamp.
3. Compare `Luma`, `RawSharp`, and `NormSharp` in dim lighting (in focus vs intentionally out of focus) to see if dim ISO grain inflates `NormSharp` and whether we should tighten the dark floor or switch `BlurryRule` to a hybrid/capped gain.
4. Test **Capture → Zoom inspect → Retake** repeatedly to verify CameraX/AVFoundation stream stop/resume stays deadlock-free.

---
## Prompt 7 (2026-11-25T19:48:25Z)

I ran the release build on real hardware — primarily an iPhone 16 Pro Max (iOS 26.6.1, BGRA8888) and a quick sanity check on an Android phone (release APK, YUV420) — testing on an embossed metallic coin (Flat mode), an upright keyboard (Wall mode), a ceiling LED lamp, and dark/covered frames.

Here are the actual numbers and issues I observed:

1. Performance & format:
   - iPhone 16 Pro Max (BGRA8888): 29.9 FPS in bright light, 23.9–24.2 FPS in normal indoor light (iOS auto-drops camera FPS indoors), Eval: 0.17–1.6 ms (occasional ~3.2 ms spike), RawY: 0..255 (FULL 0-255).
   - Android sanity check (YUV420): 29.3 FPS, Eval: 3.01 ms, RawY: 3..255 (auto-latched to FULL 0-255).
   - No thermal throttling or UI stutter during continuous use, and Capture -> Zoom -> Retake worked repeatedly without deadlocks.

2. Signal behavior on real surfaces:
   - Coin (Flat): too close / out of focus gave RawSharp 11–26 (NormSharp 15–22) -> correctly blocked as Blurry; focused at ~15 cm (Tilt 3.9–6.2°) gave RawSharp 290–419 (NormSharp 275–385) -> cleanly passed after 3 frames and captured sharp photos.
   - Upright keyboard (Wall): Tilt > 10° blocked cleanly; straight at 3.4–7.4° gave RawSharp 415–1798 (NormSharp 586–3139) -> crisp capture.
   - Covered / dark test: Luma 2.6, RawSharp 1.5, NormSharp 24.2 -> blocked as Too dark (even with dark brightness gain, sharpness stayed well below 80 and TooDark took priority).

3. Real bugs & limitations I hit:
   - iOS lifecycle crash during screenshot/app-switch: taking a screenshot fired `AppLifecycleState.inactive`, and `_teardownCameraOnly()` disposed `CameraController` before `state` moved off `streaming`, briefly throwing `CameraException(Disposed CameraController, buildPreview() was called on a disposed CameraController)`. I fixed this in `camera_session_controller.dart` and `capture_screen.dart` by transitioning `state` to `uninitialized` before disposing and guarding `CameraPreview`.
   - Directional motion blur false pass: panning horizontally across the upright keyboard visibly blurred horizontal detail, yet RawSharp still hit ~823 (NormSharp ~899) and stayed Ready because strong vertical contrast between key rows kept the isotropic Laplacian high.
   - Auto-Exposure masking localized glare: pointing directly at a bright ceiling LED fixture only clipped 2.5% of ROI pixels on iPhone (5.4% on Android) because camera AE darkened the surrounding ceiling, keeping whole-ROI glare below the 8% threshold.
   - Minor iOS setup friction: needed `pod install` + `Runner.xcworkspace` to resolve `camera_avfoundation`, plus enabling Developer Mode / Xcode DDI on iOS 26.

Please:
1. Verify my lifecycle fix in `camera_session_controller.dart` and `capture_screen.dart` and run `flutter analyze` + `flutter test`.
2. Write a clear, honest, concise `LOG.md` at the root of `manetho_capture_v2/` covering: what we tried in order, what broke or surprised us, exact device measurements, decisions & trade-offs (portrait lock, `ResolutionPreset.medium` vs full-res stills, skipping `permission_handler`, whole-ROI glare & isotropic Laplacian limits), and concrete next steps (4x4 tile hotspot glare, gyro/motion gate or directional Sobel min(Gx, Gy), dual-resolution native capture). Keep the tone direct and matter-of-fact — no fluff or buzzwords. add this video to foltder also

### Assistant Response

All three items are done:

### 1. Lifecycle Fix Verification
- Checked [camera_session_controller.dart](lib/core/camera/camera_session_controller.dart#L286-L297) — moving `state.value` to `CameraSessionState.uninitialized` before `await _teardownCameraOnly()` is sound (and `_cameraController` is nulled synchronously before the first `await` inside `_teardownCameraOnly()`).
- Spotted one remaining edge case in [capture_screen.dart](lib/features/capture/capture_screen.dart#L205-L216): while on `CapturedPreviewScreen` (`sessionState == CameraSessionState.captured`), the underlying `CaptureScreen` route kept `CameraPreview(ctrl)` mounted, so taking a screenshot *on the preview screen* could still trigger `Disposed CameraController` when `inactive` disposed `ctrl` while `state.value` stayed `captured`. Added an early `SizedBox.shrink()` guard for `CameraSessionState.captured` so `CameraPreview` unmounts cleanly during preview review as well.

### 2. Engineering Log & Demo Video
- Created [LOG.md](LOG.md) at the root of `manetho_capture_v2/` covering build progression, exact iPhone 16 Pro Max and Android measurements, bugs/surprises, architectural trade-offs, and next steps (4×4 tile hotspot glare, gyro/directional Sobel motion guard, dual-resolution native capture).
- Copied your recording into the project root at [demo_capture.mp4](demo_capture.mp4) (12 MB) and linked it from `LOG.md`.

### 3. Verification
- `cd /Users/mac/Desktop/manetho_capture_v2 && flutter analyze` → **No issues found**
- `cd /Users/mac/Desktop/manetho_capture_v2 && flutter test -r expanded` → **31/31 tests passed**
