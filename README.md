# ScreenPrank

A SwiftUI iOS prank app that simulates a dead, unresponsive screen.

## Features
- **Activation delay** (`3s`, `5s`, `10s`) with circular countdown ring
- **Screen styles:** `Pure Black` or `Dead Battery` (brief dim red battery icon on tap)
- **Exit:** Press **Volume Down** once (or **3-finger double-tap** anywhere as a backup)
- **Optional fake lock screen** on exit with swipe-up dismissal
- Automatic brightness & volume restoration (including when backgrounding the app)
- Persisted settings via `UserDefaults`

## Build IPA with GitHub Actions
Every push to `main` (or manual run under the **Actions** tab) runs `.github/workflows/build-ipa.yml` on `macos-latest`:
1. Generates `ScreenPrank.xcodeproj` via [XcodeGen](https://github.com/yonaskolb/XcodeGen) from `project.yml`.
2. Builds an unsigned Release `.app` for `iphoneos`.
3. Packages `Payload/ScreenPrank.app` into `ScreenPrank.ipa`.
4. Uploads `ScreenPrank.ipa` both as the `ScreenPrank-IPA` workflow artifact and to the `latest` GitHub pre-release for direct download.

## Install with Sideloadly
1. Download `ScreenPrank.ipa` from **Releases -> latest** (or unzip the `ScreenPrank-IPA` artifact from **Actions**).
2. Connect your iPhone to your PC and open **Sideloadly**.
3. Drag `ScreenPrank.ipa` into Sideloadly, enter your Apple ID, and click **Start**.
4. On your iPhone: **Settings -> General -> VPN & Device Management** -> trust your Apple ID profile.
5. Enable **Developer Mode** if prompted (**Settings -> Privacy & Security -> Developer Mode**).
