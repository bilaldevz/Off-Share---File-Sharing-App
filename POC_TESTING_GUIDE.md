# OffShare §4.14 Hardware Feasibility & Transfer POC Guide

This guide walks through verifying **SRS §4.14** on your physical **Windows 10/11 PC** and **Android 10+ phone** with internet disconnected.

---

## 1. Automated Verification Already Passing

- **Dart Core (`packages/offshare_core`)**: `5/5` tests pass (`dart test`), covering ephemeral ECDSA P-256 TLS 1.3 certs, QR cert pinning, UDP `53318` discovery, `SEC-07` fingerprint verification, chunked SHA-256 verification, `.part` deletion on tamper, collision-safe file naming, 5-attempt lockout, admission expiry/rotation, and 5-receiver FIFO ordering.
- **Windows Bridge (`native/windows/OffShareNetHelper`)**: Compiled on `.NET 10` (`net10.0-windows10.0.19041.0`) and probed on `Intel(R) Wi-Fi 6 AX201 160MHz` (`wifiPresent=true`, `wifiEnabled=true`, `wifiDirectSupported=true`, `mobileHotspotConflict=false`).
- **Flutter App (`app/`)**: Analyzed with zero lints and compiled with Kotlin `OffShareNetworkPlugin` (`LocalOnlyHotspot` + `WifiNetworkSpecifier` + `bindProcessToNetwork`) and `OffShareMediaStorePlugin` (`MediaStore.Downloads IS_PENDING=1`).

---

## 2. Live Offline Hardware Validation Steps

### Step A: Deploy the POC APK to your Android 10+ Phone
Connect your Android phone over USB (with USB Debugging enabled), then run from `d:\offshare\app`:
```powershell
flutter run --no-version-check
```
*(Or install the built APK directly: `adb install build\app\outputs\flutter-apk\app-debug.apk`)*

Tap **Grant Permissions** in the top banner on Android to allow Nearby Wi-Fi Devices (or Location on Android 10–12) and Camera.

---

### Step B: Test 1 — Windows Hosts (`WiFiDirectLegacySettings`) → Android Joins (QR & Code)
1. **Disconnect Windows from the internet / home router** (keep Wi-Fi enabled). Ensure Windows Mobile Hotspot in Windows Settings is **OFF**.
2. On Windows, start the Windows POC host from `d:\offshare\packages\offshare_core`:
   ```powershell
   dart run bin/win_poc.dart send D:\path\to\any_test_file.zip
   ```
   Confirm startup prints **`=== OFFSHARE WINDOWS HOST READY (<ms>) ===`** in **< 15,000 ms** along with `Wi-Fi SSID`, `Passphrase`, `6-Digit Code`, `Verify Code (SEC-07)`, and `QR JSON`.
3. **Android QR Join Test**:
   - On Android, open **Receive (Join)** → tap **Scan Sender QR Code** (or test Code Join manually by connecting Android Wi-Fi to the displayed `OffShare-XXXX` SSID).
   - Tap **Connect** on Android's mandatory system confirmation dialog.
   - Verify transfer streams and finishes with **`Downloads/OffShare/<filename>`** verified via SHA-256 (and repeat with **Mobile Data / LTE enabled** on Android to verify `bindProcessToNetwork` prevents routing onto LTE!).

---

### Step C: Test 2 — Android Hosts (`LocalOnlyHotspot`) → Windows Joins (Code + `SEC-07`)
1. Disconnect Android from Wi-Fi router (turn on Mobile Data too if testing LTE isolation).
2. On Android, open **Send (Host)** → tap **+ 256KB Probe File** (or **Pick Local Files**) → tap **Start Hosting**.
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

### What to Record Before Phase 2 (Full 8-Screen UI)
- [ ] Windows SoftAP startup time (`< 15s`) & driver stability on your Wi-Fi card
- [ ] Android `LocalOnlyHotspot` startup time (`< 15s`)
- [ ] Both `Windows -> Android` and `Android -> Windows` transfers pass with LTE enabled
- [ ] Large file test (`> 500 MB` / `> 2 GB`) stays flat in memory (`Task Manager` / Android Studio Profiler)
- [ ] Up to 5 simultaneous queued connections tested cleanly
