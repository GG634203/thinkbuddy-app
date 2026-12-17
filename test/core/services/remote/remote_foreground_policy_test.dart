import 'dart:async';

import 'package:Kelivo/core/models/mobile_background_settings.dart';
import 'package:Kelivo/core/services/mobile_background.dart';
import 'package:Kelivo/core/services/remote/relay_connection.dart';
import 'package:Kelivo/core/services/remote/remote_session_service.dart';
import 'package:Kelivo/l10n/app_localizations_en.dart';
import 'package:Kelivo/l10n/app_localizations_zh.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _noNotifications({
  required String conversationId,
  String? title,
  String? body,
}) async {}

/// Pins the M4-a foreground policy: which connection states keep the Android
/// foreground service alive, the localized notification labels, and the
/// setRemoteActive bridge into the native snapshot / tap channel.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('remoteActiveFor', () {
    test('every state between ticket resolution and draining stays active', () {
      for (final state in <RemoteConnState>[
        RemoteConnState.resolvingTicket,
        RemoteConnState.dialing,
        RemoteConnState.transportOpen,
        RemoteConnState.ready,
        RemoteConnState.draining,
        RemoteConnState.backoff,
        RemoteConnState.failed,
      ]) {
        expect(remoteActiveFor(state), isTrue, reason: '$state must be active');
      }
    });

    test('idle and blocked end the remote-active period', () {
      expect(remoteActiveFor(RemoteConnState.idle), isFalse);
      expect(remoteActiveFor(RemoteConnState.blocked), isFalse);
    });

    test('the classification covers every enum value', () {
      final active = RemoteConnState.values.where(remoteActiveFor).toSet();
      final inactive = RemoteConnState.values
          .where((state) => !remoteActiveFor(state))
          .toSet();
      expect(active.union(inactive), RemoteConnState.values.toSet());
      expect(active.intersection(inactive), isEmpty);
    });
  });

  group('remote notification l10n', () {
    test('English and Chinese titles include the desktop name', () {
      final en = AppLocalizationsEn();
      final zh = AppLocalizationsZh();
      expect(en.remoteNotificationTitle('书房电脑'), contains('书房电脑'));
      expect(en.remoteNotificationTitle('书房电脑'), 'Controlling 书房电脑');
      expect(zh.remoteNotificationTitle('书房电脑'), '正在遥控 书房电脑');
      expect(en.remoteNotificationBody, 'Connected');
      expect(zh.remoteNotificationBody, '已连接');
    });
  });

  group('MobileBackgroundCoordinator remote active', () {
    const channel = MethodChannel('test.remote_active_background');
    final calls = <MethodCall>[];
    Future<dynamic> Function(MethodCall)? intercept;

    List<Map<String, dynamic>> snapshots() => calls
        .where((call) => call.method == 'sync')
        .map((call) => Map<String, dynamic>.from(call.arguments as Map))
        .toList();

    setUp(() {
      calls.clear();
      intercept = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            if (intercept != null) return intercept!(call);
            if (call.method == 'sync' || call.method == 'getStatus') {
              return <String, dynamic>{'remoteActive': true};
            }
            return null;
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('unsupported platforms never call the native channel', () async {
      final coordinator = MobileBackgroundCoordinator(
        platform: TargetPlatform.windows,
        channel: channel,
        notificationSender: _noNotifications,
      );
      addTearDown(coordinator.dispose);

      await coordinator.setRemoteActive(true, deviceName: '书房电脑');
      await coordinator.setRemoteActive(false);

      expect(calls, isEmpty);
      expect(coordinator.lastError, isNull);
    });

    test(
      'active state and localized labels ride one revisioned snapshot',
      () async {
        final l10n = AppLocalizationsZh();
        final coordinator = MobileBackgroundCoordinator(
          platform: TargetPlatform.android,
          channel: channel,
          notificationSender: _noNotifications,
        );
        addTearDown(coordinator.dispose);
        await coordinator.configure(const MobileBackgroundSettings(), l10n);
        calls.clear();

        await coordinator.setRemoteActive(true, deviceName: '书房电脑');
        final first = snapshots();
        expect(first, hasLength(1));
        expect(first.single['remoteActive'], isTrue);
        final labels = Map<String, dynamic>.from(first.single['labels'] as Map);
        expect(labels['remoteTitle'], '正在遥控 书房电脑');
        expect(labels['remoteBody'], '已连接');
        final revision = first.single['revision'] as int;

        // Same state and name: no redundant sync (and no revision bump).
        await coordinator.setRemoteActive(true, deviceName: '书房电脑');
        expect(snapshots(), hasLength(1));

        await coordinator.setRemoteActive(true, deviceName: '办公室');
        final second = snapshots();
        expect(second, hasLength(2));
        expect(second.last['revision'] as int, greaterThan(revision));
        expect(second.last['remoteActive'], isTrue);
        expect(
          Map<String, dynamic>.from(
            second.last['labels'] as Map,
          )['remoteTitle'],
          '正在遥控 办公室',
        );

        await coordinator.setRemoteActive(false);
        final third = snapshots();
        expect(third, hasLength(3));
        expect(third.last['remoteActive'], isFalse);
      },
    );

    test('openRemote from native emits on remoteTaps', () async {
      final coordinator = MobileBackgroundCoordinator(
        platform: TargetPlatform.android,
        channel: channel,
        notificationSender: _noNotifications,
      );
      addTearDown(coordinator.dispose);
      final taps = <void>[];
      final subscription = coordinator.remoteTaps.listen(taps.add);
      addTearDown(subscription.cancel);
      await coordinator.setRemoteActive(true, deviceName: 'pc');

      final response = Completer<void>();
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            channel.name,
            const StandardMethodCodec().encodeMethodCall(
              const MethodCall('openRemote'),
            ),
            (_) => response.complete(),
          );
      await response.future;
      await Future<void>.delayed(Duration.zero);

      expect(taps, hasLength(1));
      expect(coordinator.takePendingRemoteTap(), isFalse);
    });

    test(
      'takePendingRemote delivered during initialize is buffered once',
      () async {
        intercept = (call) async {
          if (call.method == 'takePendingRemote') return true;
          return null;
        };
        final coordinator = MobileBackgroundCoordinator(
          platform: TargetPlatform.android,
          channel: channel,
          notificationSender: _noNotifications,
        );
        addTearDown(coordinator.dispose);

        await coordinator.setRemoteActive(true, deviceName: 'pc');

        expect(
          calls.where((call) => call.method == 'takePendingRemote'),
          isNotEmpty,
        );
        expect(coordinator.takePendingRemoteTap(), isTrue);
        expect(coordinator.takePendingRemoteTap(), isFalse);
      },
    );
  });
}
