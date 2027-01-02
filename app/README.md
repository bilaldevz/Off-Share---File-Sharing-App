# OffShare

OffShare transfers files directly between nearby Android and Windows devices over a temporary local Wi-Fi network. It does not require an account, cloud service, or internet connection.

The Flutter app shares the transfer workflow across platforms. Android uses native Wi-Fi and MediaStore integrations; Windows uses the `OffShareNetHelper` process for Wi-Fi Direct hosting.

## Requirements

- Flutter 3.41 or later and Dart 3.11 or later.
- Android 10 or later for Android builds and local hotspot APIs.
- Windows 10/11 with a Wi-Fi adapter that supports Wi-Fi Direct legacy mode.
- .NET 10 runtime on Windows to run the network helper.
- Windows desktop builds also require Flutter's Windows desktop support, Visual Studio's **Desktop development with C++** workload, CMake tools, a Windows SDK, and Windows Developer Mode (for plugin symlinks).

Windows Wi-Fi Direct support depends on the adapter, driver, OS version, and local policy. Build success does not establish hardware compatibility.

## Run and test

From the `app` directory:

```powershell
flutter pub get
flutter analyze
flutter test
flutter run
```

Build an Android APK:

```powershell
flutter build apk --release
```

Build the Windows desktop app:

```powershell
flutter config --enable-windows-desktop
flutter doctor -v
flutter build windows --release
```

The Windows runner publishes `OffShareNetHelper` beside the app executable. The helper is framework-dependent, so the .NET 10 runtime must be present on the Windows device.

## Hardware validation

Automated tests cover the core transfer protocol using local test networking. They do not replace tests on physical devices. Use the repository's [hardware POC test guide](../POC_TESTING_GUIDE.md) and verify Android-to-Android, Android-to-Windows, Windows-to-Android, and Windows-to-Windows with internet access disabled.

Before calling the first release validated, measure hotspot startup time, discovery and SEC-07 fingerprint confirmation, TLS behavior in packaged builds, cancellation and cleanup, large-file memory use, and sequential delivery to five receivers on supported hardware.
