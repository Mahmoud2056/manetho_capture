# Manetho Capture

Real-time Flutter camera quality gate for photographing carved stone inscriptions and embossed surfaces (coins, plaques). Built in pure Dart using `camera` and `sensors_plus` with no ML or native CV libraries.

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
