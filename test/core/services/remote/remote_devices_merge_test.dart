import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/remote_repository.dart';
import 'package:Kelivo/core/services/remote/remote_devices_api.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// Pins the M2 merge rules between the local Drift table and `/relay/devices`:
/// * local Drift is the authoritative *set*: remote rows absent locally are
///   never inserted, local rows absent remotely stay visible;
/// * remote name/platform win, except an empty remote value never erases a
///   better local one;
/// * `relay.presence` updates only the current desktop row and `online:false`
///   leaves `lastSeenAt` untouched.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;
  late RemoteRepository repository;

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    repository = RemoteRepository(database);
    await repository.upsertDesktop(
      deviceId: 'm_desktop',
      name: '本地名字',
      platform: 'windows',
      pairedAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
    );
    await repository.upsertDesktop(
      deviceId: 'm_second',
      name: '第二台',
      platform: 'macos',
      pairedAt: DateTime.fromMillisecondsSinceEpoch(1700000001000),
    );
  });

  tearDown(() async {
    await database.close();
  });

  test('new rows default to online=false and lastSeenAt=null', () async {
    final desktop = await repository.findDesktop('m_desktop');
    expect(desktop, isNotNull);
    expect(desktop!.online, isFalse);
    expect(desktop.lastSeenAt, isNull);
    expect(desktop.displayName, '本地名字');
  });

  test('a remote snapshot updates an existing row and never inserts one', () async {
    await repository.applyDeviceSnapshot(
      deviceId: 'm_desktop',
      name: '远端名字',
      platform: 'macos',
      online: true,
    );
    // Remote has a desktop this phone never paired with.
    await repository.applyDeviceSnapshot(
      deviceId: 'm_ghost',
      name: '不是我的电脑',
      platform: 'windows',
      online: true,
    );
    // Remote omits m_second entirely: it must remain listed locally.
    final desktops = await repository.listDesktops();
    expect(desktops.map((d) => d.deviceId).toSet(), <String>{
      'm_desktop',
      'm_second',
    });

    final updated = await repository.findDesktop('m_desktop');
    expect(updated!.name, '远端名字');
    expect(updated.platform, 'macos');
    expect(updated.online, isTrue);
    expect(await repository.findDesktop('m_ghost'), isNull);

    final untouched = await repository.findDesktop('m_second');
    expect(untouched!.name, '第二台');
    expect(untouched.platform, 'macos');
    expect(untouched.online, isFalse);
  });

  test('empty remote name/platform never erases the local value', () async {
    await repository.applyDeviceSnapshot(
      deviceId: 'm_desktop',
      name: '',
      platform: '',
      online: true,
    );

    final desktop = await repository.findDesktop('m_desktop');
    expect(desktop!.name, '本地名字');
    expect(desktop.platform, 'windows');
    expect(desktop.online, isTrue);
  });

  test('presence updates one row and offline keeps the old lastSeenAt', () async {
    final seen = DateTime.utc(2026, 5, 1, 12, 30, 15);
    await repository.updatePresence(
      deviceId: 'm_desktop',
      online: true,
      lastSeenAt: seen,
    );

    final online = await repository.findDesktop('m_desktop');
    expect(online!.online, isTrue);
    expect(online.lastSeenAt?.toUtc(), seen);
    // The other paired desktop is untouched by a presence frame.
    final other = await repository.findDesktop('m_second');
    expect(other!.online, isFalse);
    expect(other.lastSeenAt, isNull);

    // online:false carries no ts; the previous lastSeenAt must survive.
    await repository.updatePresence(deviceId: 'm_desktop', online: false);
    final offline = await repository.findDesktop('m_desktop');
    expect(offline!.online, isFalse);
    expect(offline.lastSeenAt?.toUtc(), seen);
  });

  group('RemoteDeviceSummary.tryParse', () {
    test('reads the relay device shape verbatim', () {
      final summary = RemoteDeviceSummary.tryParse(<String, Object?>{
        'device_id': 'm_desktop',
        'name': '办公室台式',
        'platform': 'windows',
        'online': true,
        'pod': 'relay-7d8f9c-x2k4p',
        'created_at': '2026-01-02T03:04:05Z',
      });

      expect(summary, isNotNull);
      expect(summary!.deviceId, 'm_desktop');
      expect(summary.name, '办公室台式');
      expect(summary.platform, 'windows');
      expect(summary.online, isTrue);
      expect(summary.pod, 'relay-7d8f9c-x2k4p');
      expect(summary.createdAt, DateTime.utc(2026, 1, 2, 3, 4, 5));
    });

    test('offline row has pod null and defaults missing strings to empty', () {
      final summary = RemoteDeviceSummary.tryParse(<String, Object?>{
        'device_id': 'm_desktop',
        'online': false,
      });

      expect(summary!.online, isFalse);
      expect(summary.pod, isNull);
      expect(summary.name, '');
      expect(summary.platform, '');
      expect(summary.createdAt, isNull);
    });

    test('rows without a usable device_id are rejected', () {
      expect(RemoteDeviceSummary.tryParse(null), isNull);
      expect(RemoteDeviceSummary.tryParse('m_desktop'), isNull);
      expect(RemoteDeviceSummary.tryParse(<String, Object?>{}), isNull);
      expect(
        RemoteDeviceSummary.tryParse(<String, Object?>{'device_id': ''}),
        isNull,
      );
    });
  });
}
