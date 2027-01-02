# OffShare Next Implementation Plan

## Goal

Finish and validate the current OffShare V1 on **Android 10+ and Windows 10/11**. The next developer should use a machine with enough disk space and the required Android/Windows toolchains, then complete builds, fix concrete blockers, and run the physical-device matrix. Do not mark the project release-ready based on analysis or local protocol tests alone.

V1 scope is offline local transfer, both send and receive on Android and Windows, QR/code pairing where supported, TLS-protected transfers with SHA-256 verification, and sequential delivery to up to five receivers. iOS and cloud services are out of scope.

## Handoff state

- Branch: `integration/offshare-main-sync`
- Base commit: `6bd6a7e`
- The implementation currently has **uncommitted changes** and a new untracked `app/windows/` directory. The commit alone does not contain the work described below.
- Before starting, receive the complete working tree (including untracked files), or arrange a reviewed commit/branch containing those changes. Do not reset, clean, or overwrite them.
- Current local validation: Flutter analysis clean; Flutter widget tests `1/1`; core Dart analysis clean; core tests `6/6`; .NET 10 helper build/framework-dependent publish succeeded.
- Previous Android APK build did not finish, and Windows Flutter build was blocked by missing C++ desktop prerequisites and Developer Mode. No physical Android device was connected and no end-to-end transfer has been verified.
- This machine currently has only about 312 MiB free on `D:`. Disk space is machine-specific and changes over time; check the friend's build volume before restoring/building.
- The command examples use `D:\offshare`; replace that prefix with the actual repository path on the friend's computer if it differs.

## Phase 1 — Receive the work and establish a clean baseline

1. Confirm the branch and inspect `git status --short`. Preserve every incoming modification, especially `app/windows/`.
2. Confirm the Flutter/Dart versions against [app/README.md](app/README.md). Run `flutter doctor -v`, `dotnet --info`, and check free disk space.
3. Confirm these prerequisites:
   - Flutter and Dart versions supported by the repository.
   - Android SDK, Android build tools, a supported JDK, and USB debugging/device access for Android.
   - .NET 10 SDK/runtime.
   - For Windows desktop: Visual Studio **Desktop development with C++**, CMake tools, Windows SDK, and Windows Developer Mode.
4. Run the current baseline before editing:

   ```powershell
   Set-Location D:\offshare\app
   flutter analyze --no-pub
   flutter test --no-pub

   Set-Location D:\offshare\packages\offshare_core
   dart analyze
   dart test
   ```

   Expected baseline: clean analysis, `1/1` Flutter widget test, and `6/6` core tests. Investigate failures against the received diff; do not discard incoming work to make the baseline pass.

## Phase 2 — Build and smoke-test Android

1. From `D:\offshare\app`, build a debug APK first, then a release APK:

   ```powershell
   flutter build apk --debug --no-pub
   flutter build apk --release --no-pub
   ```

2. If Gradle fails, capture the first actionable error and fix the underlying issue. If storage is low, stop and resolve capacity before retrying; do not repeatedly launch builds that cannot complete.
3. Install and launch on a physical Android 10+ device. Verify:
   - Permission setup and recovery from denied permissions.
   - File picker access, hosting with `LocalOnlyHotspot`, and stop/cleanup.
   - Joining a Windows hotspot by code and, once a Windows UI build is available, scanning its QR.
   - Incoming offer accept/decline, transfer progress/cancel, verified output in `Downloads/OffShare`, and no `.part` residue.
   - With mobile data enabled, transfer traffic remains on the local Wi-Fi network.
4. Record Android model, Android version, build variant, permission outcomes, hotspot startup time, and any failure logs. Do not record credentials or private files in the report.

## Phase 3 — Build and smoke-test Windows

1. Enable Flutter Windows desktop support if needed, confirm all `flutter doctor -v` Windows prerequisites, then build:

   ```powershell
   Set-Location D:\offshare\app
   flutter config --enable-windows-desktop
   flutter build windows --release --no-pub
   ```

2. Verify the build output contains the Flutter app and `OffShareNetHelper` beside the executable. The helper is framework-dependent; confirm .NET 10 runtime availability on the target PC.
3. Launch the packaged app and verify capabilities, send/receive navigation, QR display/scanning, network error visibility, and session/helper shutdown.
4. Also run the Windows helper probe and CLI smoke tests from `D:\offshare\packages\offshare_core`:

   ```powershell
   dart run bin\win_poc.dart probe
   ```

   Use `send <test-file>` and `receive` only with a second physical device on the local test network. Confirm the helper stops its hotspot when the app exits or crashes.
5. If Windows build prerequisites are unavailable, report the exact missing component and leave this phase blocked; a helper-only build is not a Windows app build.

## Phase 4 — Resolve product/runtime blockers

Compare actual app behavior with [OffShare_SRS_Chapters_1_to_4.docx](OffShare_SRS_Chapters_1_to_4.docx), [app/README.md](app/README.md), and [POC_TESTING_GUIDE.md](POC_TESTING_GUIDE.md). Fix only confirmed defects, keeping Android and Windows behavior consistent.

At minimum, specifically verify:

- Windows Wi-Fi Direct legacy-host compatibility with the target adapter/driver and Mobile Hotspot conflict handling.
- Actual hotspot interface address, gateway, and broadcast discovery; no fixed subnet/gateway assumptions.
- Android network binding and permission behavior across supported Android versions.
- SEC-07 fingerprint comparison happens before pairing; invalid code/lockout and admission expiry behave correctly.
- Packaged-build TLS certificate pinning and file integrity verification.
- Cancellation, disconnect, app exit, helper crash, and failed hotspot shutdown clean up listeners, files, secrets, and native networking; failures must be visible and retryable.
- Destination collision naming, large-file streaming/memory usage, and safe removal of incomplete `.part` files.

Add focused regression tests for any bug fixed. Preserve existing `dart analyze`/`flutter analyze` cleanliness.

## Phase 5 — Physical offline transfer matrix

Use real devices with internet access disabled. For Android-to-Android, use two Android devices; for Windows-to-Windows, use two compatible Windows PCs/adapters. Test code joining and QR wherever both app builds expose the feature.

| Sender → receiver | Minimum result |
|---|---|
| Android → Android | Pair, accept, receive, SHA-256 verified |
| Android → Windows | Pair, accept, receive, SHA-256 verified |
| Windows → Android | Pair, accept, receive, SHA-256 verified |
| Windows → Windows | Pair, accept, receive, SHA-256 verified |

For each supported direction, also test:

- Offline operation; repeat Android transfers with mobile data enabled and verify no transfer uses mobile data.
- Small file, multiple files, duplicate destination names, and a file larger than 500 MB (and >2 GB if practical); observe memory and verify the final hashes.
- Invalid code, five-attempt lockout, wrong SEC-07 fingerprint, declined offer, and sender/receiver cancellation.
- Wi-Fi loss, hotspot stop, app exit, and helper exit during an active or queued session.
- Up to five sequential receivers; record order and outcome for each. The requirement is sequential service, not five simultaneous transfers.
- Host startup time against the SRS target of less than 15 seconds.

Record devices/OS/adapter, test conditions, elapsed times, pass/fail, and sanitized error details in `POC_TESTING_GUIDE.md`. Mark unavailable hardware cases **blocked**, not passed.

## Phase 6 — Release readiness and handoff

1. Re-run both analysis/test suites and produce clean Android release and Windows release builds.
2. Verify install/launch on target hardware from the packaged builds, not only debug/run-from-source.
3. Update the README and hardware guide to reflect only verified facts, including outstanding SRS items and exact prerequisites.
4. Review `git diff --check`, inspect the final diff, and ensure no generated secrets, test payloads, local paths, or temporary publish artifacts were added.
5. Report:
   - Commit/branch tested and toolchain versions.
   - Build and test commands/results.
   - Hardware matrix with evidence and any blocked cases.
   - Known limitations and whether all V1 acceptance criteria passed.

**Definition of done:** Both release builds succeed; all automated checks pass; all four physical transfer directions pass offline on supported hardware; security, cancellation, cleanup, large-file, and five-receiver checks are evidenced; and all remaining SRS questions are resolved or explicitly accepted as release limitations. Until then, describe the project as implementation-in-progress, not complete.

## Current reference documents

- [SRS chapters 1–4](OffShare_SRS_Chapters_1_to_4.docx)
- [App build requirements](app/README.md)
- [Hardware POC guide](POC_TESTING_GUIDE.md)
- [Core transfer tests](packages/offshare_core/test/offshare_core_test.dart)
