import 'dart:async';

import 'package:flutter/services.dart';
import 'package:offshare_core/offshare_core.dart';

/// Flutter MethodChannel / EventChannel adapter connecting Dart core
/// to Kotlin LocalOnlyHotspot + WifiNetworkSpecifier (Android 10+).
class AndroidNetworkAdapter implements NetworkPlatform {
  static const MethodChannel _method = MethodChannel('com.offshare/network');
  static const EventChannel _events =
      EventChannel('com.offshare/network_events');

  Stream<NativeNetworkEvent>? _cachedEvents;

  @override
  Future<NetworkCapabilities> checkCapabilities() async {
    final map = await _method.invokeMapMethod<String, dynamic>(
      'checkCapabilities',
    );
    return _capabilitiesFromMap(map ?? const {});
  }

  Future<NetworkCapabilities> requestPermissions() async {
    final map = await _method.invokeMapMethod<String, dynamic>(
      'requestPermissions',
    );
    return _capabilitiesFromMap(map ?? const {});
  }

  @override
  Future<HotspotHostResult> startHost({
    String? preferredSsid,
    String? preferredPassphrase,
  }) async {
    final map = await _method.invokeMapMethod<String, dynamic>('startHost');
    if (map == null) {
      throw StateError('Empty hotspot start response from Android');
    }
    return HotspotHostResult(
      ssid: map['ssid'] as String? ?? 'OffShare-Hotspot',
      passphrase: map['passphrase'] as String? ?? '',
      localIp: map['localIp'] as String?,
      interfaceName: map['interfaceName'] as String?,
    );
  }

  @override
  Future<void> stopHost() async {
    await _method.invokeMethod('stopHost');
  }

  @override
  Future<HotspotInterfaceInfo> joinNetwork({
    required String ssid,
    required String passphrase,
  }) async {
    final map = await _method.invokeMapMethod<String, dynamic>('joinNetwork', {
      'ssid': ssid,
      'passphrase': passphrase,
    });
    if (map == null) {
      throw StateError('Failed to join Android hotspot');
    }
    return _ifaceFromMap(map);
  }

  @override
  Future<void> leaveNetwork() async {
    await _method.invokeMethod('leaveNetwork');
  }

  @override
  Future<List<HotspotInterfaceInfo>> getHotspotInterfaces() async {
    final list = await _method.invokeListMethod<dynamic>(
      'getHotspotInterfaces',
    );
    if (list == null) return const [];
    return list
        .whereType<Map<dynamic, dynamic>>()
        .map((m) => _ifaceFromMap(Map<String, dynamic>.from(m)))
        .toList();
  }

  @override
  Stream<NativeNetworkEvent> get events {
    _cachedEvents ??= _events.receiveBroadcastStream().map((raw) {
      final map = Map<String, dynamic>.from(raw as Map);
      final type = switch (map['type'] as String?) {
        'hostReady' => NativeNetworkEventType.hostReady,
        'hostStopped' => NativeNetworkEventType.hostStopped,
        'clientConnected' => NativeNetworkEventType.clientConnected,
        'clientDisconnected' => NativeNetworkEventType.clientDisconnected,
        'joinedNetworkAvailable' =>
          NativeNetworkEventType.joinedNetworkAvailable,
        'joinedNetworkLost' => NativeNetworkEventType.joinedNetworkLost,
        _ => NativeNetworkEventType.hardwareError,
      };
      return NativeNetworkEvent(
        type: type,
        message: map['message'] as String?,
      );
    });
    return _cachedEvents!;
  }

  NetworkCapabilities _capabilitiesFromMap(Map<String, dynamic> map) {
    return NetworkCapabilities(
      wifiPresent: map['wifiPresent'] as bool? ?? true,
      wifiEnabled: map['wifiEnabled'] as bool? ?? false,
      canHostHotspot: map['canHostHotspot'] as bool? ?? false,
      mobileHotspotConflict: map['mobileHotspotConflict'] as bool? ?? false,
      locationOrNearbyPermissionGranted:
          map['locationOrNearbyPermissionGranted'] as bool? ?? false,
      cameraPermissionGranted: map['cameraPermissionGranted'] as bool? ?? false,
      platformDetails: map['platformDetails'] as String?,
    );
  }

  HotspotInterfaceInfo _ifaceFromMap(Map<String, dynamic> map) {
    return HotspotInterfaceInfo(
      interfaceName: map['interfaceName'] as String? ?? 'wlan0',
      localIp: map['localIp'] as String? ?? '0.0.0.0',
      subnetMask: map['subnetMask'] as String? ?? '255.255.255.0',
      gatewayIp: map['gatewayIp'] as String?,
      broadcastIp: map['broadcastIp'] as String?,
      ssid: map['ssid'] as String?,
      isWifiDirect: map['isWifiDirect'] as bool? ?? false,
    );
  }
}
