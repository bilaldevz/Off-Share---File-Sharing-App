import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offshare_app/poc_home.dart';
import 'package:offshare_app/theme/offshare_tokens.dart';
import 'package:offshare_core/offshare_core.dart';

class _FakeNet implements NetworkPlatform {
  final _ctrl = StreamController<NativeNetworkEvent>.broadcast();
  @override
  Future<NetworkCapabilities> checkCapabilities() async =>
      const NetworkCapabilities(
        wifiPresent: true,
        wifiEnabled: true,
        canHostHotspot: true,
        platformDetails: 'WidgetTest',
      );
  @override
  Stream<NativeNetworkEvent> get events => _ctrl.stream;
  @override
  Future<List<HotspotInterfaceInfo>> getHotspotInterfaces() async => const [];
  @override
  Future<HotspotInterfaceInfo> joinNetwork({
    required String ssid,
    required String passphrase,
  }) =>
      throw UnimplementedError();
  @override
  Future<void> leaveNetwork() async {}
  @override
  Future<HotspotHostResult> startHost({
    String? preferredSsid,
    String? preferredPassphrase,
  }) =>
      throw UnimplementedError();
  @override
  Future<void> stopHost() async {}
}

class _FakeStore implements SafeFileStore {
  @override
  Future<PendingFileHandle> openPending({
    required String fileId,
    required String originalFileName,
    required int expectedSize,
  }) =>
      throw UnimplementedError();
}

void main() {
  testWidgets('OffShare POC app renders Send and Receive tabs', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: OffShareTokens.buildTheme(Brightness.light),
        home: PocHomePage(
          networkPlatform: _FakeNet(),
          fileStore: _FakeStore(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('OffShare §4.14 Hardware POC'), findsOneWidget);
    expect(find.text('Send (Host)'), findsOneWidget);
    expect(find.text('Receive (Join)'), findsOneWidget);
    expect(find.text('Start Hosting'), findsOneWidget);
  });
}
