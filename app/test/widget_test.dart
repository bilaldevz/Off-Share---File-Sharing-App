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
  }) => throw UnimplementedError();
  @override
  Future<void> leaveNetwork() async {}
  @override
  Future<HotspotHostResult> startHost({
    String? preferredSsid,
    String? preferredPassphrase,
  }) => throw UnimplementedError();
  @override
  Future<void> stopHost() async {}
}

class _FakeStore implements SafeFileStore {
  @override
  Future<PendingFileHandle> openPending({
    required String fileId,
    required String originalFileName,
    required int expectedSize,
  }) => throw UnimplementedError();
}

void main() {
  testWidgets('OffShare home routes to local file selection', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: OffShareTokens.buildTheme(Brightness.light),
        home: OffShareHomePage(
          networkPlatform: _FakeNet(),
          fileStore: _FakeStore(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('OffShare'), findsOneWidget);
    expect(find.text('Share nearby. Stay offline.'), findsOneWidget);
    expect(find.text('Send files'), findsOneWidget);
    expect(find.text('Receive files'), findsOneWidget);

    await tester.tap(find.text('Send files'));
    await tester.pumpAndSettle();
    expect(find.text('Choose files'), findsOneWidget);
    expect(find.text('Browse local files'), findsOneWidget);
    expect(find.text('Start sharing'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Start sharing'),
          )
          .onPressed,
      isNull,
    );
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Receive files'));
    await tester.pumpAndSettle();
    expect(find.text('Join a session'), findsOneWidget);
    expect(find.text('Six-digit session code'), findsOneWidget);
    expect(find.text('Discover and pair'), findsOneWidget);
  });
}
