import 'dart:async';
import 'dart:developer' as developer;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../../core/enums/subscription_status.dart';
import '../../../../core/enums/subscription_tier.dart';
import '../../domain/entities/subscription_entity.dart';
import '../datasources/subscription_remote_datasource.dart';
import '../models/subscription_model.dart';
import '../repositories/subscription_repository_impl.dart';

export '../../../../core/enums/subscription_tier.dart' show SubscriptionTier;

const int freeSavedPropertiesLimit = 3;

final ValueNotifier<UserSubscription> appSubscriptionNotifier = ValueNotifier(
  const UserSubscription.free(),
);

class SubscriptionPlan {
  final SubscriptionTier tier;
  final String title;
  final String priceLabel;
  final String billingLabel;
  final List<String> features;

  const SubscriptionPlan({
    required this.tier,
    required this.title,
    required this.priceLabel,
    required this.billingLabel,
    required this.features,
  });
}

class UserSubscription {
  final SubscriptionTier tier;
  final SubscriptionStatus status;
  final DateTime? expiresAt;

  const UserSubscription({
    required this.tier,
    this.status = SubscriptionStatus.active,
    required this.expiresAt,
  });

  const UserSubscription.free()
    : tier = SubscriptionTier.free,
      status = SubscriptionStatus.inactive,
      expiresAt = null;

  bool get isPremium {
    if (status != SubscriptionStatus.active) return false;
    if (tier == SubscriptionTier.free) return false;
    final DateTime? expiry = expiresAt;
    return expiry != null && expiry.isAfter(DateTime.now());
  }

  String get planName => switch (tier) {
    SubscriptionTier.free => 'Free',
    SubscriptionTier.monthly => 'Monthly Premium',
    SubscriptionTier.yearly => 'Yearly Premium',
  };

  UserSubscription copyWith({
    SubscriptionTier? tier,
    SubscriptionStatus? status,
    DateTime? expiresAt,
    bool clearExpiresAt = false,
  }) {
    return UserSubscription(
      tier: tier ?? this.tier,
      status: status ?? this.status,
      expiresAt: clearExpiresAt ? null : expiresAt ?? this.expiresAt,
    );
  }

  factory UserSubscription.fromPreferences(SharedPreferences preferences) {
    final SubscriptionTier tier = _subscriptionTierFromStorage(
      preferences.getString(_subscriptionTierPrefsKey),
    );
    final DateTime? expiresAt = _parseDateTime(
      preferences.getString(_subscriptionExpiresAtPrefsKey),
    );
    final SubscriptionStatus status = _subscriptionStatusFromStorage(
      preferences.getString(_subscriptionStatusPrefsKey),
    );
    return UserSubscription(
      tier: tier,
      status: status,
      expiresAt: tier == SubscriptionTier.free ? null : expiresAt,
    );
  }

  factory UserSubscription.fromProfileMap(Map<String, dynamic> map) {
    final SubscriptionTier tier = _subscriptionTierFromStorage(
      map['tier']?.toString() ?? map['subscription_tier']?.toString(),
    );
    final SubscriptionStatus status = _subscriptionStatusFromStorage(
      map['status']?.toString() ?? map['subscription_status']?.toString(),
    );
    final DateTime? expiresAt = _parseDateTime(
      map['subscription_expires_at'] ?? map['expires_at'] ?? map['renewal_at'],
    );
    return UserSubscription(
      tier: tier,
      status: status,
      expiresAt: tier == SubscriptionTier.free ? null : expiresAt,
    );
  }

  static UserSubscription? maybeFromProfileMap(Map<String, dynamic> map) {
    final bool hasTier =
        map.containsKey('tier') || map.containsKey('subscription_tier');
    final bool hasExpiry =
        map.containsKey('subscription_expires_at') ||
        map.containsKey('expires_at');
    if (!hasTier && !hasExpiry) return null;
    return UserSubscription.fromProfileMap(map);
  }

  /// Bridge: convert a [SubscriptionEntity] from the clean-arch layer
  /// into a [UserSubscription] for the notifier.
  factory UserSubscription.fromEntity(SubscriptionEntity entity) {
    return UserSubscription(
      tier: entity.tier,
      status: entity.status,
      expiresAt: entity.expiresAt,
    );
  }
}

const List<SubscriptionPlan> subscriptionPlans = [
  SubscriptionPlan(
    tier: SubscriptionTier.free,
    title: 'Free',
    priceLabel: '₱0',
    billingLabel: 'Current starter access',
    features: ['Browse lot listings', 'Message agents', 'Save up to 3 lots'],
  ),
  SubscriptionPlan(
    tier: SubscriptionTier.monthly,
    title: 'Monthly Premium',
    priceLabel: '₱199',
    billingLabel: 'Per month',
    features: [
      'Unlimited saved lots',
      'Premium-only feature gates',
      'Ready for store billing hookup',
    ],
  ),
  SubscriptionPlan(
    tier: SubscriptionTier.yearly,
    title: 'Yearly Premium',
    priceLabel: '₱1,999',
    billingLabel: 'Per year',
    features: [
      'Everything in Monthly Premium',
      'Longer subscription window',
      'Best value',
    ],
  ),
];

class SubscriptionService {
  SubscriptionService._();

  static Timer? _expiryTimer;
  static Timer? _realtimeRetryTimer;
  static RealtimeChannel? _subscriptionChannel;
  static int _generation = 0;

  static int _invalidateRefreshes() {
    _expiryTimer?.cancel();
    _expiryTimer = null;
    return ++_generation;
  }

  static bool _isCurrent(int generation, String? expectedUserId) {
    if (generation != _generation) return false;
    return expectedUserId == null ||
        SubscriptionRemoteDatasource().currentUserId == expectedUserId;
  }

  static Future<void> initialize() async {
    final int generation = _invalidateRefreshes();
    _stopRealtime();
    appSubscriptionNotifier.value = const UserSubscription.free();
    String? userId;
    try {
      final datasource = SubscriptionRemoteDatasource();
      userId = datasource.currentUserId;
      final SubscriptionEntity? subscription = await SubscriptionRepositoryImpl(
        remoteDatasource: datasource,
      ).getCurrentSubscription();
      if (!_isCurrent(generation, userId)) return;
      if (subscription != null) {
        await _syncFromEntity(
          subscription,
          expectedUserId: userId,
          expectedGeneration: generation,
        );
      } else {
        await clear();
      }
      if (billingQueueEnabled &&
          userId != null &&
          _isCurrent(generation + 1, userId)) {
        _startRealtime(userId);
      }
    } catch (error, stackTrace) {
      developer.log(
        'Unable to refresh subscription during app initialization',
        name: 'SubscriptionService',
        error: error,
        stackTrace: stackTrace,
      );
      if (billingQueueEnabled &&
          userId != null &&
          _isCurrent(generation, userId)) {
        _startRealtime(userId);
      }
    }
  }

  static Future<UserSubscription> loadCurrentSubscription() async {
    final SharedPreferences preferences = await SharedPreferences.getInstance();
    return UserSubscription.fromPreferences(preferences);
  }

  /// Called by [SubscriptionController] to push entity changes
  /// into the global notifier so all widgets react immediately.
  static Future<void> syncFromEntity(SubscriptionEntity entity) async {
    await _syncFromEntity(entity);
  }

  static Future<void> _syncFromEntity(
    SubscriptionEntity entity, {
    String? expectedUserId,
    int? expectedGeneration,
  }) async {
    if (expectedGeneration != null &&
        !_isCurrent(expectedGeneration, expectedUserId)) {
      return;
    }
    final int generation = _invalidateRefreshes();
    final UserSubscription subscription = UserSubscription.fromEntity(entity);
    await _saveSubscription(subscription, generation, expectedUserId);
  }

  static Future<void> clear({bool stopRealtime = true}) =>
      _clearSubscription(stopRealtime: stopRealtime);

  static Future<void> _clearSubscription({required bool stopRealtime}) async {
    final int generation = _invalidateRefreshes();
    if (stopRealtime) _stopRealtime();
    final SharedPreferences preferences = await SharedPreferences.getInstance();
    if (!_isCurrent(generation, null)) return;
    await preferences.remove(_subscriptionTierPrefsKey);
    if (!_isCurrent(generation, null)) return;
    await preferences.remove(_subscriptionStatusPrefsKey);
    if (!_isCurrent(generation, null)) return;
    await preferences.remove(_subscriptionExpiresAtPrefsKey);
    if (!_isCurrent(generation, null)) return;
    appSubscriptionNotifier.value = const UserSubscription.free();
  }

  static Future<void> _saveSubscription(
    UserSubscription subscription,
    int generation,
    String? expectedUserId,
  ) async {
    final SharedPreferences preferences = await SharedPreferences.getInstance();
    if (!_isCurrent(generation, expectedUserId)) return;
    await preferences.setString(
      _subscriptionTierPrefsKey,
      subscription.tier.name,
    );
    if (!_isCurrent(generation, expectedUserId)) return;
    await preferences.setString(
      _subscriptionStatusPrefsKey,
      subscription.status.name,
    );
    if (!_isCurrent(generation, expectedUserId)) return;
    if (subscription.expiresAt == null) {
      await preferences.remove(_subscriptionExpiresAtPrefsKey);
    } else {
      await preferences.setString(
        _subscriptionExpiresAtPrefsKey,
        subscription.expiresAt!.toIso8601String(),
      );
    }
    if (!_isCurrent(generation, expectedUserId)) return;
    appSubscriptionNotifier.value = subscription;
    _scheduleExpiryRefresh(subscription, generation);
  }

  static void _scheduleExpiryRefresh(
    UserSubscription subscription,
    int generation,
  ) {
    final DateTime? expiresAt = subscription.expiresAt;
    if (!billingQueueEnabled || !subscription.isPremium || expiresAt == null) {
      return;
    }
    final Duration delay =
        expiresAt.difference(DateTime.now()) + const Duration(seconds: 1);
    _expiryTimer = Timer(
      delay.isNegative ? Duration.zero : delay,
      () => unawaited(_refreshSubscription(generation)),
    );
  }

  static Future<void> _refreshSubscription(int generation) async {
    if (!_isCurrent(generation, null)) return;
    final datasource = SubscriptionRemoteDatasource();
    final String? userId = datasource.currentUserId;
    if (userId == null) {
      await clear();
      return;
    }
    try {
      final SubscriptionEntity? subscription = await SubscriptionRepositoryImpl(
        remoteDatasource: datasource,
        allowCachedSubscriptionOnError: false,
      ).getCurrentSubscription();
      if (!_isCurrent(generation, userId)) return;
      if (subscription == null) {
        await _clearSubscription(stopRealtime: false);
      } else {
        await _syncFromEntity(
          subscription,
          expectedUserId: userId,
          expectedGeneration: generation,
        );
      }
    } catch (error, stackTrace) {
      developer.log(
        'Unable to refresh subscription',
        name: 'SubscriptionService',
        error: error,
        stackTrace: stackTrace,
      );
      if (_isCurrent(generation, userId) && _realtimeRetryTimer == null) {
        _expiryTimer?.cancel();
        _expiryTimer = Timer(
          const Duration(minutes: 1),
          () => unawaited(_refreshSubscription(generation)),
        );
      }
    }
  }

  static void _startRealtime(String userId) {
    final client = Supabase.instance.client;
    final channel = client.channel('billing-subscription-$userId');
    _subscriptionChannel = channel;

    void onChange(PostgresChangePayload payload) {
      if (_subscriptionChannel != channel ||
          SubscriptionRemoteDatasource().currentUserId != userId) {
        return;
      }
      if (payload.newRecord['user_id'] != userId) {
        developer.log(
          'Ignored a subscription change without the expected user',
          name: 'SubscriptionService',
        );
        unawaited(_refreshSubscription(_generation));
        return;
      }
      unawaited(_applyRealtimeSubscription(payload.newRecord, userId));
    }

    channel
        .onPostgresChanges(
          event: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'subscriptions',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'user_id',
            value: userId,
          ),
          callback: onChange,
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'subscriptions',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'user_id',
            value: userId,
          ),
          callback: onChange,
        )
        .subscribe((status, error) {
          if (_subscriptionChannel != channel ||
              SubscriptionRemoteDatasource().currentUserId != userId) {
            return;
          }
          if (status == RealtimeSubscribeStatus.subscribed) {
            _realtimeRetryTimer?.cancel();
            _realtimeRetryTimer = null;
            unawaited(_refreshSubscription(_generation));
          } else {
            developer.log(
              'Subscription realtime unavailable: ${status.name}',
              name: 'SubscriptionService',
              error: error,
            );
            _realtimeRetryTimer ??= Timer.periodic(
              const Duration(minutes: 1),
              (_) => unawaited(_refreshSubscription(_generation)),
            );
          }
        });
  }

  static Future<void> _applyRealtimeSubscription(
    Map<String, dynamic> record,
    String userId,
  ) async {
    try {
      await _syncFromEntity(
        SubscriptionModel.fromMap(record),
        expectedUserId: userId,
        expectedGeneration: _generation,
      );
    } catch (error, stackTrace) {
      developer.log(
        'Unable to apply subscription update',
        name: 'SubscriptionService',
        error: error,
        stackTrace: stackTrace,
      );
      unawaited(_refreshSubscription(_generation));
    }
  }

  static void _stopRealtime() {
    _realtimeRetryTimer?.cancel();
    _realtimeRetryTimer = null;
    final channel = _subscriptionChannel;
    _subscriptionChannel = null;
    if (channel != null) {
      unawaited(_removeRealtime(channel));
    }
  }

  static Future<void> _removeRealtime(RealtimeChannel channel) async {
    try {
      await Supabase.instance.client.removeChannel(channel);
    } catch (error, stackTrace) {
      developer.log(
        'Unable to remove subscription realtime channel',
        name: 'SubscriptionService',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}

const String _subscriptionTierPrefsKey = 'subscription_tier';
const String _subscriptionStatusPrefsKey = 'subscription_status';
const String _subscriptionExpiresAtPrefsKey = 'subscription_expires_at';

SubscriptionTier _subscriptionTierFromStorage(String? value) {
  switch ((value ?? '').trim().toLowerCase()) {
    case 'monthly':
      return SubscriptionTier.monthly;
    case 'yearly':
      return SubscriptionTier.yearly;
    default:
      return SubscriptionTier.free;
  }
}

DateTime? _parseDateTime(Object? value) {
  if (value == null) return null;
  if (value is DateTime) return value;
  return DateTime.tryParse(value.toString());
}

SubscriptionStatus _subscriptionStatusFromStorage(String? value) {
  switch ((value ?? '').trim().toLowerCase()) {
    case 'active':
      return SubscriptionStatus.active;
    case 'expired':
      return SubscriptionStatus.expired;
    case 'cancelled':
    case 'canceled':
      return SubscriptionStatus.cancelled;
    case 'paused':
      return SubscriptionStatus.paused;
    default:
      return SubscriptionStatus.inactive;
  }
}
