# Pi Roam iOS Wrapper

A minimal, zero-dependency SwiftUI iOS wrapper for any Pi Roam server (iOS 26.2+).

## What it does (Phase 1 — Read-only & Invisible)
- **Works with 100% of Pi Roam apps and public/custom React plugins** unmodified.
- **Official `piHost` v1 bridge (`HostBridge.swift`):** Implements Pi Roam's native host handshake (`hello`, `ready`, `values`, `appearance`, `route`, `signedOut`, `bye`) with strict main-frame + origin verification, proper `titlebarArea` layout below Dynamic Island, and automatic safe-area updates on rotation.
- **Clean UX & reliability:** Remembers your last route, shows an encrypted last-screen snapshot cover until `piHost` reports `ready`, supports file downloads (share sheet), JS dialogs for sandboxed widgets, sign-in link retries, and server/sign-out management (shake device or Simulator `Device → Shake`).
- **Zero bloat:** 6 small Swift files, zero third-party dependencies, generalized for any HTTPS Pi Roam server.

## Opening in Xcode

### Option A: Using XcodeGen (recommended)
```bash
brew install xcodegen
cd pi-roam-ios
xcodegen generate
open PiRoam.xcodeproj
```

### Option B: Manual Xcode project
1. Create a new **iOS App** (SwiftUI, iOS 26.2+) in Xcode.
2. Add the 6 Swift files from `PiRoam/`, `PiRoam/Info.plist`, and `PiRoam/Assets.xcassets`.
3. Build and run on an iOS Simulator or device, then enter your Pi Roam HTTPS URL (e.g., `https://raghav-pi-roam.exe.xyz`).
