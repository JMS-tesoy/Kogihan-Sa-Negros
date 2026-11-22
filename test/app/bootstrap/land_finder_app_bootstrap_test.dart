import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kogihan_sa_negros/app/bootstrap/land_finder_app_bootstrap.dart';
import 'package:kogihan_sa_negros/app/config/mapbox_config.dart';
import 'package:kogihan_sa_negros/features/map/presentation/screens/map_tab.dart';

void main() {
  test('resolveMapboxAccessToken trims the env value', () {
    final token = resolveMapboxAccessToken(
      env: {'MAPBOX_ACCESS_TOKEN': '  token-value  '},
    );

    expect(token, 'token-value');
  });

  test('resolveMapboxAccessToken returns empty for missing token', () {
    final token = resolveMapboxAccessToken(env: {});

    expect(token, isEmpty);
  });

  testWidgets('Basic smoke test', (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: Center(child: Text('Smoke Test'))),
      ),
    );

    expect(find.text('Smoke Test'), findsOneWidget);
    expect(find.byType(MaterialApp), findsOneWidget);
  });

  testWidgets('skips mobile Mapbox initialization on web', (
    WidgetTester tester,
  ) async {
    final previousToken = MapboxConfig.accessToken;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMessageHandler('flutter/assets', (message) async {
      if (message == null) return null;
      final key = utf8.decode(
        message.buffer.asUint8List(
          message.offsetInBytes,
          message.lengthInBytes,
        ),
      );
      if (key != '.env') return null;
      return ByteData.sublistView(
        Uint8List.fromList(utf8.encode('MAPBOX_ACCESS_TOKEN=test_token')),
      );
    });
    addTearDown(() {
      messenger.setMockMessageHandler('flutter/assets', null);
      MapboxConfig.accessToken = previousToken;
    });

    await initializeMapboxConfiguration();

    expect(MapboxConfig.accessToken, 'test_token');
  }, skip: !kIsWeb);

  testWidgets('shows the web map availability message', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MapTab(savedProperties: const {}, onToggleSave: (_) {}),
        ),
      ),
    );

    expect(find.text('Map unavailable in this browser.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, skip: !kIsWeb);
}
