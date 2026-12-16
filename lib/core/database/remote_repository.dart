import 'package:drift/drift.dart';

import 'app_database.dart';

/// A computer this phone has paired with, as the UI needs it.
class PairedDesktop {
  const PairedDesktop({
    required this.deviceId,
    required this.name,
    required this.platform,
    required this.pairedAt,
    this.online = false,
    this.lastSeenAt,
  });

  /// The desktop's relay device id — `d=` on `/ws/phone`.
  final String deviceId;
  final String name;
  final String platform;
  final DateTime pairedAt;

  /// Last known online snapshot. `false` may mean "offline" or "never
  /// observed"; [lastSeenAt] tells them apart.
  final bool online;

  /// Last time the desktop was observed online (`relay.presence.ts`), or null
  /// when it has never been seen online.
  final DateTime? lastSeenAt;

  String get displayName => name.isEmpty ? deviceId : name;
}

/// Resume point of one turn.
class TurnCursor {
  const TurnCursor({
    required this.turnId,
    required this.deviceId,
    required this.lastSeq,
    this.sessionId,
  });

  final String turnId;
  final String deviceId;

  /// Max `seq` rendered. Sent back as `after_seq` (exclusive upstream).
  final int lastSeq;

  final String? sessionId;
}

/// A command queued while offline.
class PendingCommand {
  const PendingCommand({
    required this.commandId,
    required this.deviceId,
    required this.frameJson,
    required this.createdAt,
  });

  final String commandId;
  final String deviceId;

  /// The exact bytes to re-send: rebuilding the frame would risk a new id.
  final String frameJson;

  final DateTime createdAt;
}

/// Reads and writes the three remote-control tables.
///
/// The paired-desktop table is the local, authoritative set. `GET /relay/devices`
/// only refreshes columns on rows that already exist here — it never inserts a
/// desktop this phone has not paired with (tapping it could not connect).
class RemoteRepository {
  RemoteRepository(this._db);

  final AppDatabase _db;

  /// Devices page source. Ordered by pairing time so the list is stable.
  Stream<List<PairedDesktop>> watchDesktops() {
    final query = _db.select(_db.remotePairedDesktopRows)
      ..orderBy([(row) => OrderingTerm.desc(row.pairedAt)]);
    return query.watch().map(
      (rows) => rows.map(_desktopOf).toList(growable: false),
    );
  }

  Future<List<PairedDesktop>> listDesktops() async {
    final rows = await (_db.select(
      _db.remotePairedDesktopRows,
    )..orderBy([(row) => OrderingTerm.desc(row.pairedAt)])).get();
    return rows.map(_desktopOf).toList(growable: false);
  }

  Future<PairedDesktop?> findDesktop(String deviceId) async {
    final row = await (_db.select(
      _db.remotePairedDesktopRows,
    )..where((t) => t.deviceId.equals(deviceId))).getSingleOrNull();
    return row == null ? null : _desktopOf(row);
  }

  /// Upsert: re-pairing an already known desktop must not fail or duplicate.
  ///
  /// Presence columns keep their defaults on insert; a re-pair resets them,
  /// which is honest — the next snapshot or frame fills them again.
  Future<void> upsertDesktop({
    required String deviceId,
    required String name,
    required String platform,
    required DateTime pairedAt,
  }) {
    return _db
        .into(_db.remotePairedDesktopRows)
        .insertOnConflictUpdate(
          RemotePairedDesktopRowsCompanion.insert(
            deviceId: deviceId,
            name: Value(name),
            platform: Value(platform),
            pairedAt: pairedAt,
          ),
        );
  }

  /// Applies one `GET /relay/devices` entry to an existing local row.
  ///
  /// `name`/`platform` come from the remote (the user may have renamed the
  /// computer); `online` is the snapshot. Rows absent locally are left alone —
  /// an UPDATE on a missing primary key affects zero rows on purpose, which is
  /// what enforces "local is the authoritative set".
  ///
  /// An empty remote `name`/`platform` does not erase a better local value:
  /// before the desktop has announced its name the list answers with `""`,
  /// and overwriting a real name with an empty one would make the row worse.
  Future<void> applyDeviceSnapshot({
    required String deviceId,
    required String name,
    required String platform,
    required bool online,
  }) {
    return (_db.update(_db.remotePairedDesktopRows)
          ..where((t) => t.deviceId.equals(deviceId)))
        .write(
          RemotePairedDesktopRowsCompanion(
            name: name.isEmpty ? const Value.absent() : Value(name),
            platform: platform.isEmpty ? const Value.absent() : Value(platform),
            online: Value(online),
          ),
        );
  }

  /// Updates the online flag (and, when the frame carries a real timestamp,
  /// `lastSeenAt`) of one paired desktop.
  ///
  /// [lastSeenAt] must be derived from `relay.presence.ts` (epoch seconds), not
  /// from the local clock: the frame's arrival time is not when the desktop was
  /// last seen. `online:false` frames carry no `ts` and leave it untouched.
  Future<void> updatePresence({
    required String deviceId,
    required bool online,
    DateTime? lastSeenAt,
  }) {
    return (_db.update(_db.remotePairedDesktopRows)
          ..where((t) => t.deviceId.equals(deviceId)))
        .write(
          RemotePairedDesktopRowsCompanion(
            online: Value(online),
            lastSeenAt: lastSeenAt == null
                ? const Value.absent()
                : Value(lastSeenAt),
          ),
        );
  }

  static PairedDesktop _desktopOf(RemotePairedDesktopRow row) => PairedDesktop(
    deviceId: row.deviceId,
    name: row.name,
    platform: row.platform,
    pairedAt: row.pairedAt,
    online: row.online,
    lastSeenAt: row.lastSeenAt,
  );

  Future<void> removeDesktop(String deviceId) => (_db.delete(
    _db.remotePairedDesktopRows,
  )..where((t) => t.deviceId.equals(deviceId))).go();

  /// Newest unfinished turn for [deviceId], used to resume after a restart.
  Future<TurnCursor?> loadLatestCursor(String deviceId) async {
    final row =
        await (_db.select(_db.remoteTurnCursorRows)
              ..where((t) => t.deviceId.equals(deviceId))
              ..orderBy([(t) => OrderingTerm.desc(t.updatedAt)])
              ..limit(1))
            .getSingleOrNull();
    return row == null ? null : _cursorOf(row);
  }

  Future<TurnCursor?> loadCursor(String turnId) async {
    final row = await (_db.select(
      _db.remoteTurnCursorRows,
    )..where((t) => t.turnId.equals(turnId))).getSingleOrNull();
    return row == null ? null : _cursorOf(row);
  }

  /// `lastSeq` is written as-is; callers pass the max seen, never `seq + 1`.
  Future<void> saveCursor({
    required String turnId,
    required String deviceId,
    required int lastSeq,
    String? sessionId,
    DateTime? updatedAt,
  }) {
    return _db
        .into(_db.remoteTurnCursorRows)
        .insertOnConflictUpdate(
          RemoteTurnCursorRowsCompanion.insert(
            turnId: turnId,
            deviceId: deviceId,
            lastSeq: lastSeq,
            sessionId: Value(sessionId),
            updatedAt: updatedAt ?? DateTime.now(),
          ),
        );
  }

  /// Clears the cursor once a turn is finished, so a restart does not try to
  /// resume a turn that already completed.
  Future<void> deleteCursor(String turnId) => (_db.delete(
    _db.remoteTurnCursorRows,
  )..where((t) => t.turnId.equals(turnId))).go();

  Future<void> enqueueCommand({
    required String commandId,
    required String deviceId,
    required String frameJson,
    DateTime? createdAt,
  }) {
    return _db
        .into(_db.remoteOutboxRows)
        .insertOnConflictUpdate(
          RemoteOutboxRowsCompanion.insert(
            commandId: commandId,
            deviceId: deviceId,
            frameJson: frameJson,
            createdAt: createdAt ?? DateTime.now(),
          ),
        );
  }

  /// Unacked commands for [deviceId], oldest first (order matters for cancel).
  Future<List<PendingCommand>> pendingCommands(String deviceId) async {
    final rows =
        await (_db.select(_db.remoteOutboxRows)
              ..where(
                (t) => t.deviceId.equals(deviceId) & t.acked.equals(false),
              )
              ..orderBy([(t) => OrderingTerm.asc(t.createdAt)]))
            .get();
    return rows
        .map(
          (row) => PendingCommand(
            commandId: row.commandId,
            deviceId: row.deviceId,
            frameJson: row.frameJson,
            createdAt: row.createdAt,
          ),
        )
        .toList(growable: false);
  }

  Future<void> markCommandAcked(String commandId) async {
    await (_db.update(_db.remoteOutboxRows)
          ..where((t) => t.commandId.equals(commandId)))
        .write(const RemoteOutboxRowsCompanion(acked: Value(true)));
  }

  Future<void> deleteCommand(String commandId) => (_db.delete(
    _db.remoteOutboxRows,
  )..where((t) => t.commandId.equals(commandId))).go();

  static TurnCursor _cursorOf(RemoteTurnCursorRow row) => TurnCursor(
    turnId: row.turnId,
    deviceId: row.deviceId,
    lastSeq: row.lastSeq,
    sessionId: row.sessionId,
  );
}
