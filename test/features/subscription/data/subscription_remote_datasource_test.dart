import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kogihan_sa_negros/core/enums/subscription_status.dart';
import 'package:kogihan_sa_negros/features/subscription/data/datasources/subscription_remote_datasource.dart';
import 'package:kogihan_sa_negros/features/subscription/data/repositories/subscription_repository_impl.dart';
import 'package:kogihan_sa_negros/features/subscription/data/services/subscription_service.dart';
import 'package:kogihan_sa_negros/features/subscription/domain/entities/subscription_entity.dart';
import 'package:kogihan_sa_negros/features/subscription/presentation/controllers/subscription_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final previousHttpOverrides = HttpOverrides.current;
  const userId = '12345678-1234-4234-8234-123456789abc';
  late HttpServer server;
  late SupabaseClient client;
  final requests = <Uri>[];
  var failRefresh = false;
  var failNextRefresh = false;
  var failOnRealtimeSubscribe = false;
  var noSubscription = false;
  var realtimeLeaves = 0;
  var globalInitialized = false;
  var subscriptionTier = 'monthly';
  Completer<void>? refreshGate;
  late Completer<WebSocket> realtimeJoined;
  String? realtimeTopic;

  setUpAll(() {
    HttpOverrides.global = null;
  });

  tearDownAll(() {
    HttpOverrides.global = previousHttpOverrides;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    requests.clear();
    failRefresh = false;
    failNextRefresh = false;
    failOnRealtimeSubscribe = false;
    noSubscription = false;
    realtimeLeaves = 0;
    subscriptionTier = 'monthly';
    refreshGate = null;
    realtimeJoined = Completer<WebSocket>();
    realtimeTopic = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        final socket = await WebSocketTransformer.upgrade(request);
        socket.listen((rawMessage) {
          final message = jsonDecode(rawMessage as String) as Map;
          final event = message['event'];
          if (event == 'phx_join' || event == 'phx_leave') {
            if (event == 'phx_leave') realtimeLeaves++;
            if (event == 'phx_join' && failOnRealtimeSubscribe) {
              failNextRefresh = true;
              subscriptionTier = 'yearly';
            }
            realtimeTopic = message['topic'] as String;
            final config = message['payload']['config'] as Map?;
            final filters = config?['postgres_changes'] as List?;
            socket.add(
              jsonEncode({
                'topic': message['topic'],
                'event': 'phx_reply',
                'ref': message['ref'],
                'payload': {
                  'status': 'ok',
                  'response': {
                    if (filters != null)
                      'postgres_changes': [
                        for (var i = 0; i < filters.length; i++)
                          {...filters[i] as Map, 'id': i + 1},
                      ],
                  },
                },
              }),
            );
            if (event == 'phx_join' && !realtimeJoined.isCompleted) {
              realtimeJoined.complete(socket);
            }
          }
        });
        return;
      }
      requests.add(request.uri);
      request.response.headers.contentType = ContentType.json;
      if (request.uri.path == '/auth/v1/token') {
        String encode(Map<String, Object> value) => base64Url
            .encode(utf8.encode(jsonEncode(value)))
            .replaceAll('=', '');
        final expiry = DateTime.now().toUtc().add(const Duration(hours: 1));
        final token =
            '${encode({'alg': 'none', 'typ': 'JWT'})}.'
            '${encode({'sub': userId, 'exp': expiry.millisecondsSinceEpoch ~/ 1000})}.x';
        request.response.write(
          jsonEncode({
            'access_token': token,
            'token_type': 'bearer',
            'expires_in': 3600,
            'refresh_token': 'test-refresh',
            'user': {
              'id': userId,
              'aud': 'authenticated',
              'app_metadata': <String, Object>{},
              'user_metadata': <String, Object>{},
              'created_at': '2026-01-01T00:00:00Z',
            },
          }),
        );
      } else if (request.uri.path == '/rest/v1/rpc/refresh_my_subscription' &&
          (failRefresh || failNextRefresh)) {
        failNextRefresh = false;
        request.response.statusCode = 503;
        request.response.write(jsonEncode({'message': 'database unavailable'}));
      } else if (request.uri.path == '/rest/v1/rpc/refresh_my_subscription' ||
          request.uri.path == '/rest/v1/subscriptions') {
        if (request.uri.path == '/rest/v1/rpc/refresh_my_subscription') {
          await refreshGate?.future;
        }
        final subscription = {
          'id': 'subscription-1',
          'tier': subscriptionTier,
          'status': 'active',
          'expires_at': '2099-01-01T00:00:00Z',
        };
        request.response.write(
          jsonEncode(
            noSubscription
                ? (request.method == 'GET' ? [] : null)
                : (request.method == 'GET' ? [subscription] : subscription),
          ),
        );
      } else {
        request.response.statusCode = 404;
        request.response.write(jsonEncode({'message': 'unexpected request'}));
      }
      await request.response.close();
    });

    client = SupabaseClient(
      'http://${server.address.address}:${server.port}',
      'test-anon-key',
      authOptions: const AuthClientOptions(autoRefreshToken: false),
    );
    await client.auth.signInWithPassword(
      email: 'test@example.invalid',
      password: 'test-password',
    );
    requests.clear();
  });

  tearDown(() async {
    if (refreshGate != null && !refreshGate!.isCompleted) {
      refreshGate!.complete();
    }
    if (globalInitialized) {
      await SubscriptionService.clear();
      await Supabase.instance.dispose();
      globalInitialized = false;
    }
    await client.dispose();
    await server.close(force: true);
  });

  Future<void> signInGlobal() async {
    await Supabase.initialize(
      url: 'http://${server.address.address}:${server.port}',
      anonKey: 'test-anon-key',
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false),
    );
    globalInitialized = true;
    await Supabase.instance.client.auth.signInWithPassword(
      email: 'test@example.invalid',
      password: 'test-password',
    );
    requests.clear();
  }

  void sendUpdate(WebSocket socket, String tier) {
    final record = {
      'id': 'subscription-1',
      'user_id': userId,
      'tier': tier,
      'status': 'active',
      'expires_at': '2099-01-01T00:00:00Z',
    };
    socket.add(
      jsonEncode({
        'topic': realtimeTopic,
        'event': 'postgres_changes',
        'payload': {
          'ids': [2],
          'data': {
            'schema': 'public',
            'table': 'subscriptions',
            'commit_timestamp': '2026-01-01T00:00:00Z',
            'type': 'UPDATE',
            'columns': [
              for (final key in record.keys) {'name': key, 'type': 'text'},
            ],
            'record': record,
            'old_record': <String, Object>{},
            'errors': null,
          },
        },
      }),
    );
  }

  test(
    'uses the existing subscription query when the flag is disabled',
    () async {
      final datasource = SubscriptionRemoteDatasource(
        client: client,
        refreshBillingEntitlements: false,
      );

      final subscription = await datasource.getCurrentSubscription();

      expect(subscription?.id, 'subscription-1');
      expect(requests.single.path, '/rest/v1/subscriptions');
      expect(requests.single.queryParameters['user_id'], 'eq.$userId');
    },
  );

  test(
    'refreshes the signed-in subscription when the flag is enabled',
    () async {
      final datasource = SubscriptionRemoteDatasource(
        client: client,
        refreshBillingEntitlements: true,
      );

      final subscription = await datasource.getCurrentSubscription();

      expect(subscription?.id, 'subscription-1');
      expect(requests.single.path, '/rest/v1/rpc/refresh_my_subscription');
    },
  );

  test(
    'surfaces refresh errors instead of reporting a free subscription',
    () async {
      final datasource = SubscriptionRemoteDatasource(
        client: client,
        refreshBillingEntitlements: true,
      );
      failRefresh = true;

      await expectLater(
        datasource.getSubscriptionStatus(),
        throwsA(isA<PostgrestException>()),
      );
    },
  );

  test(
    'preserves cached premium fallback for ordinary repository reads',
    () async {
      final repository = SubscriptionRepositoryImpl(
        remoteDatasource: SubscriptionRemoteDatasource(
          client: client,
          refreshBillingEntitlements: true,
        ),
      );
      expect(
        (await repository.getCurrentSubscription())?.tier,
        SubscriptionTier.monthly,
      );
      failRefresh = true;

      final cached = await repository.getCurrentSubscription();

      expect(cached?.tier, SubscriptionTier.monthly);
    },
  );

  test(
    'refreshes access when the current subscription expires',
    () async {
      await signInGlobal();
      subscriptionTier = 'yearly';

      await SubscriptionService.syncFromEntity(
        SubscriptionEntity(
          id: 'store-subscription',
          tier: SubscriptionTier.monthly,
          status: SubscriptionStatus.active,
          expiresAt: DateTime.now().add(const Duration(milliseconds: 250)),
        ),
      );

      for (var attempt = 0; attempt < 30; attempt++) {
        if (appSubscriptionNotifier.value.tier == SubscriptionTier.yearly) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }

      expect(appSubscriptionNotifier.value.tier, SubscriptionTier.yearly);
      expect(
        requests.any(
          (request) => request.path == '/rest/v1/rpc/refresh_my_subscription',
        ),
        isTrue,
      );
    },
    skip: !billingQueueEnabled,
  );

  test(
    'does not restore access after clearing an in-flight expiry refresh',
    () async {
      await signInGlobal();
      subscriptionTier = 'yearly';
      refreshGate = Completer<void>();

      await SubscriptionService.syncFromEntity(
        SubscriptionEntity(
          id: 'store-subscription',
          tier: SubscriptionTier.monthly,
          status: SubscriptionStatus.active,
          expiresAt: DateTime.now().add(const Duration(milliseconds: 250)),
        ),
      );

      for (var attempt = 0; attempt < 30; attempt++) {
        if (requests.any(
          (request) => request.path == '/rest/v1/rpc/refresh_my_subscription',
        )) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(
        requests.any(
          (request) => request.path == '/rest/v1/rpc/refresh_my_subscription',
        ),
        isTrue,
      );
      await SubscriptionService.clear();
      refreshGate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(appSubscriptionNotifier.value.tier, SubscriptionTier.free);
    },
    skip: !billingQueueEnabled,
  );

  test(
    'applies realtime updates and ignores updates after clearing',
    () async {
      await signInGlobal();
      await SubscriptionService.initialize();
      final socket = await realtimeJoined.future.timeout(
        const Duration(seconds: 5),
      );
      for (var attempt = 0; attempt < 50; attempt++) {
        if (requests
                .where(
                  (request) =>
                      request.path == '/rest/v1/rpc/refresh_my_subscription',
                )
                .length >=
            2) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));

      sendUpdate(socket, 'yearly');
      for (var attempt = 0; attempt < 50; attempt++) {
        if (appSubscriptionNotifier.value.tier == SubscriptionTier.yearly) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(appSubscriptionNotifier.value.tier, SubscriptionTier.yearly);

      await SubscriptionService.clear();
      if (socket.readyState == WebSocket.open) sendUpdate(socket, 'monthly');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(appSubscriptionNotifier.value.tier, SubscriptionTier.free);
    },
    skip: !billingQueueEnabled,
  );

  test(
    'retries initialization after a temporary refresh failure',
    () async {
      await signInGlobal();
      failNextRefresh = true;

      await SubscriptionService.initialize();
      await realtimeJoined.future.timeout(const Duration(seconds: 5));
      for (var attempt = 0; attempt < 50; attempt++) {
        if (appSubscriptionNotifier.value.tier == SubscriptionTier.monthly) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      expect(appSubscriptionNotifier.value.tier, SubscriptionTier.monthly);
    },
    skip: !billingQueueEnabled,
  );

  test(
    'keeps listening when a refresh finds no subscription',
    () async {
      await signInGlobal();
      noSubscription = true;

      await SubscriptionService.initialize();
      await realtimeJoined.future.timeout(const Duration(seconds: 5));
      for (var attempt = 0; attempt < 50; attempt++) {
        if (requests
                .where(
                  (request) =>
                      request.path == '/rest/v1/rpc/refresh_my_subscription',
                )
                .length >=
            2) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(realtimeLeaves, 0);
      expect(appSubscriptionNotifier.value.tier, SubscriptionTier.free);
    },
    skip: !billingQueueEnabled,
  );

  test(
    'keeps listening after the subscription screen finds no subscription',
    () async {
      await signInGlobal();
      noSubscription = true;
      await SubscriptionService.initialize();
      final socket = await realtimeJoined.future.timeout(
        const Duration(seconds: 5),
      );
      for (var attempt = 0; attempt < 50; attempt++) {
        if (requests
                .where(
                  (request) =>
                      request.path == '/rest/v1/rpc/refresh_my_subscription',
                )
                .length >=
            2) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final controller = SubscriptionController();
      await controller.init();
      controller.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(realtimeLeaves, 0);
      sendUpdate(socket, 'yearly');
      for (var attempt = 0; attempt < 50; attempt++) {
        if (appSubscriptionNotifier.value.tier == SubscriptionTier.yearly) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(appSubscriptionNotifier.value.tier, SubscriptionTier.yearly);
    },
    skip: !billingQueueEnabled,
  );

  test(
    'retries a failed realtime refresh even with cached premium access',
    () async {
      await runZoned(
        () async {
          await signInGlobal();
          failOnRealtimeSubscribe = true;

          await SubscriptionService.initialize();
          final preferences = await SharedPreferences.getInstance();
          expect(
            preferences.getString('cached_subscription_$userId'),
            isNotNull,
          );
          await realtimeJoined.future.timeout(const Duration(seconds: 5));

          for (var attempt = 0; attempt < 100; attempt++) {
            if (appSubscriptionNotifier.value.tier == SubscriptionTier.yearly) {
              break;
            }
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }

          expect(
            requests
                .where(
                  (request) =>
                      request.path == '/rest/v1/rpc/refresh_my_subscription',
                )
                .length,
            greaterThanOrEqualTo(3),
          );
          expect(appSubscriptionNotifier.value.tier, SubscriptionTier.yearly);
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            return parent.createTimer(
              zone,
              duration == const Duration(minutes: 1)
                  ? const Duration(milliseconds: 100)
                  : duration,
              callback,
            );
          },
        ),
      );
    },
    skip: !billingQueueEnabled,
  );
}
