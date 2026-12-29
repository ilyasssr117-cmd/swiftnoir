# NOIR — native SwiftUI

Native SwiftUI iOS port of the NOIR Flutter app. Same design, same
engine, no external dependencies (Foundation / SwiftUI / UIKit /
AVKit / WebKit / Photos only).

- Bundle id: `com.noir.app`
- Deployment target: iOS 16.1
- Design values: see `DESIGN_TOKENS.md` (extracted from the Flutter code)

## Build

Push to `main` or run the **Build NOIR iOS IPA** workflow manually.
It builds unsigned on macOS and publishes `NOIR.ipa` as a workflow
artifact and a GitHub release. Sign/install with your usual tool.
