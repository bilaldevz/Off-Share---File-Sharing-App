# OffShare §4.14 Hardware Feasibility & Transfer POC Guide

This guide walks through verifying **SRS §4.14** on your physical **Windows 10/11 PC** and **Android 10+ phone** with internet disconnected.

---

## 1. Automated Verification Status

Verified on `integration/offshare-main-sync`:

- **Dart Core (`packages/offshare_core`)**: `dart analyze` is clean and `dart test` passes `6/6` tests, covering TLS/QR transfer, UDP/code pairing, tamper cleanup, admission limits, FIFO delivery, and surfaced shutdown failures.
- **Flutter App (`app/`)**: `flutter analyze --no-pub` is clean and `flutter test --no-pub` passes `1/1` widget test.
- **Windows Bridge (`native/windows/OffShareNetHelper`)**: `.NET 10` build and framework-dependent publish succeed.

These checks do not establish hardware compatibility or a shippable build. The Android APK build did not complete in this environment, which had less than 60 MB free on `D:`; no Android device was connected. The Flutter Windows build is blocked by missing Windows C++ build tools/SDK and Developer Mode. No physical transfer tests have been completed.

---

## 2. Live Offline Hardware Validation Steps

### Step A: Deploy the POC APK to your Android 10+ Phone
Connect your Android phone over USB (with USB Debugging enabled), then run from `d:\offshare\app`:
```powershell
flutter run --no-version-check
```
*(Or install the built APK directly: `adb install build\app\outputs\flutter-apk\app-debug.apk`)*

On Android, open **Set up** and tap **Grant permissions** to allow Nearby Wi-Fi Devices (or Location on Android 10–12). Camera permission is optional and is needed only for QR scanning; code joining does not require it.

---

### Step B: Test 1 — Windows Hosts (`WiFiDirectLegacySettings`) → Android Joins (Code)
1. **Disconnect Windows from the internet / home router** (keep Wi-Fi enabled). Ensure Windows Mobile Hotspot in Windows Settings is **OFF**.
2. On Windows, start the Windows POC host from `d:\offshare\packages\offshare_core`:
   ```powershell
   dart run bin/win_poc.dart send D:\path\to\any_test_file.zip
   ```
   Confirm startup prints **`=== OFFSHARE WINDOWS HOST READY (<ms>) ===`** in **< 15,000 ms** along with `Wi-Fi SSID`, `Passphrase`, `6-Digit Code`, `Verify Code (SEC-07)`, and `QR JSON`.
3. On Android, connect to the displayed `OffShare-XXXX` network in system Wi-Fi settings. Open **Receive files**, enter the Windows **6-Digit Code**, and tap **Discover and pair**.
4. Confirm the SEC-07 fingerprint matches the Windows sender, pair, and accept the incoming offer.
5. Verify the file finishes in **`Downloads/OffShare/<filename>`** with SHA-256 verification. Repeat with mobile data enabled to verify the transfer stays on Wi-Fi.

The CLI prints QR JSON but does not render a scannable QR. Test Windows-to-Android QR scanning after the Windows Flutter desktop app can be built and displays its QR code.

---

### Step C: Test 2 — Android Hosts (`LocalOnlyHotspot`) → Windows Joins (Code + `SEC-07`)
1. Disconnect Android from Wi-Fi router (turn on Mobile Data too if testing LTE isolation).
2. On Android, open **Send files** → tap **Browse local files** → choose a test file → tap **Start sharing**.
3. Record startup time (`PASS < 15s`), **Hotspot SSID**, **Passphrase**, **6-Digit Code**, and **Verify Fingerprint (SEC-07)**.
4. On Windows:
   - Open Windows Wi-Fi flyout and connect to the Android `OffShare` hotspot SSID + Passphrase (**no internet** is expected).
   - Run from `d:\offshare\packages\offshare_core`:
     ```powershell
     dart run bin/win_poc.dart receive
     ```
   - Confirm UDP `53318` discovers the Android sender automatically (no IP typed!).
   - Confirm the printed **SEC-07 Short Verification Fingerprint** matches the Android screen (`y`), enter the **6-digit code**, and accept the offer (`y`).
   - Verify the file lands in `%USERPROFILE%\Downloads\OffShare` with `verified` status and zero `.part` leftovers.

---

## Hardware Validation Checklist

- [ ] Android → Android transfer, with internet access disabled
- [ ] Android → Windows transfer, with internet access disabled
- [ ] Windows → Android transfer, with internet access disabled
- [ ] Windows → Windows transfer, with internet access disabled
- [ ] Windows SoftAP startup time (`< 15s`) & driver stability on your Wi-Fi card
- [ ] Android `LocalOnlyHotspot` startup time (`< 15s`)
- [ ] Transfers pass with mobile data enabled on Android, without routing file data over mobile data
- [ ] Large file test (`> 500 MB` / `> 2 GB`) stays flat in memory (`Task Manager` / Android Studio Profiler)
- [ ] Up to 5 simultaneous queued connections tested cleanly
- [ ] Packaged-build TLS behavior, cancellation, and cleanup verified
