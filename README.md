# Manetho Capture

Real-time Flutter camera quality gate for photographing carved stone inscriptions and embossed surfaces (coins, plaques). Pure-Dart frame analysis (`sensors_plus` only; no OpenCV/TFLite or `package:camera`) backed by thin native dual-resolution camera plugins (AVFoundation on iOS, CameraX on Android) that stream ~640×480 frames to the quality isolate while saving full-resolution (~12 MP) stills concurrently.

## Start Here

- **[LOG.md](LOG.md)** — Engineering log, device measurements (iPhone 16 Pro Max + Android), bugs found and fixed, trade-offs, and next steps.
- **[AI_CHAT_HISTORY.md](AI_CHAT_HISTORY.md)** — Full AI prompts and responses used during the task.
- **[demo_capture.mp4](demo_capture.mp4)** — 1m 12s screen recording running on a physical iPhone 16 Pro Max (coin in `Flat` mode + upright keyboard in `Wall` mode).

## Run & Test

```bash
flutter pub get
flutter analyze
flutter test
flutter run --release
```
