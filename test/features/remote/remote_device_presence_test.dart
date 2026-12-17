import 'package:Kelivo/core/database/remote_repository.dart';
import 'package:Kelivo/core/services/remote/remote_devices_api.dart';
import 'package:Kelivo/features/remote/pages/remote_devices_page.dart';
import 'package:flutter_test/flutter_test.dart';

/// P1-1: the three-state label on a paired-computer row.
///
/// `online:false` in a fresh `/relay/devices` snapshot means offline even when
/// this phone never saw a `relay.presence` frame for that desktop (`lastSeenAt`
/// is null). "Unknown" is only for a missing snapshot with no local history.
void main() {
  PairedDesktop desktop({required bool online, DateTime? lastSeenAt}) =>
      PairedDesktop(
        deviceId: 'm_desktop',
        name: 'Desktop',
        platform: 'linux',
        pairedAt: DateTime(2026, 1, 1),
        online: online,
        lastSeenAt: lastSeenAt,
      );

  test('online=false with an available snapshot is offline', () {
    expect(
      remoteDevicePresenceOf(
        desktop(online: false),
        RemoteDevicesAvailability.available,
      ),
      RemoteDevicePresence.offline,
    );
  });

  test('online=false without a snapshot and no local history is unknown', () {
    expect(
      remoteDevicePresenceOf(
        desktop(online: false),
        RemoteDevicesAvailability.unavailable,
      ),
      RemoteDevicePresence.unknown,
    );
  });

  test('online=false without a snapshot but with lastSeenAt is offline', () {
    expect(
      remoteDevicePresenceOf(
        desktop(online: false, lastSeenAt: DateTime(2026, 1, 2)),
        RemoteDevicesAvailability.unavailable,
      ),
      RemoteDevicePresence.offline,
    );
  });

  test('a stale online=true stays online while the snapshot is unavailable', () {
    expect(
      remoteDevicePresenceOf(
        desktop(online: true),
        RemoteDevicesAvailability.unavailable,
      ),
      RemoteDevicePresence.online,
    );
  });
}
