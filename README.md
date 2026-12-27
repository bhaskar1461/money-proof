# Money Proof

A SwiftUI iOS prank app that simulates a dead, unresponsive screen.

## Features
- **Activation delay** (`3s`, `5s`, `10s`) with circular countdown ring
- **Screen styles:** `Pure Black` or `Dead Battery` (brief dim red battery icon on tap)
- **Exit (either secret code works, customizable in Setup):**
  - **Volume Sequence** (default: `Up → Up → Down → Down`, editable 2–6 presses)
  - **Corner Tap Code** (default: `TL → BR → TR → BL`, editable 2–6 invisible corner taps)
  - **Backup:** **3-finger triple-tap** anywhere on the black screen
- **Optional fake lock screen** on exit with swipe-up dismissal
- **Proximity Sensor Blackout** toggle (`UIDevice.isProximityMonitoringEnabled`) — true hardware display-off when face-down or covered
- Automatic brightness & volume restoration (including when backgrounding the app)
- Persisted settings via `UserDefaults`

## Build IPA with GitHub Actions
Every push to `main` (or manual run under the **Actions** tab) runs `.github/workflows/build-ipa.yml` on `macos-latest`:
1. Generates `MoneyProof.xcodeproj` via [XcodeGen](https://github.com/yonaskolb/XcodeGen) from `project.yml`.
2. Builds an unsigned Release `.app` for `iphoneos`.
3. Packages `Payload/MoneyProof.app` into `MoneyProof.ipa`.
4. Uploads `MoneyProof.ipa` both as the `MoneyProof-IPA` workflow artifact and to the `latest` GitHub pre-release for direct download.

## Install with Sideloadly
1. Download `MoneyProof.ipa` from **Releases -> latest** (or unzip the `MoneyProof-IPA` artifact from **Actions**).
2. Connect your iPhone to your PC and open **Sideloadly**.
3. Drag `MoneyProof.ipa` into Sideloadly, enter your Apple ID, and click **Start**.
4. On your iPhone: **Settings -> General -> VPN & Device Management** -> trust your Apple ID profile.
5. Enable **Developer Mode** if prompted (**Settings -> Privacy & Security -> Developer Mode**).
