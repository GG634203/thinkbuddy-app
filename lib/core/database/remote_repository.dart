import 'package:drift/drift.dart';

import 'app_database.dart';

/// A computer this phone has paired with, as the UI needs it.
class PairedDesktop {
  const PairedDesktop({
    required this.deviceId,
    required this.name,
    required this.platform,
    required this.pairedAt,
  });

  /// The desktop's relay device id — `d=` on `/ws/phone`.
  final String deviceId;
  final String name;
  final String platform;
  final DateTime pairedAt;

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
/// Deliberately narrow: M1's devices page reads only this local data (no
/// `GET /relay/devices`), which is what keeps it working in airplane mode.
class RemoteRepository {
  RemoteRepository(this._db);

  final AppDatabase _db;

  /// Devices page source. Ordered by pairing time so the list is stable.
  Stream<List<PairedDesktop>> watchDesktops() {
    final query = _db.select(_db.remotePairedDesktopRows)
      ..orderBy([(row) => OrderingTerm.desc(row.pairedAt)]);
    return query.watch().map(
      (rows) => rows
          .map(
            (row) => PairedDesktop(
              deviceId: row.deviceId,
              name: row.name,
              platform: row.platform,
              pairedAt: row.pairedAt,
            ),
          )
          .toList(growable: false),
    );
  }

  Future<List<PairedDesktop>> listDesktops() async {
    final rows = await (_db.select(
      _db.remotePairedDesktopRows,
    )..orderBy([(row) => OrderingTerm.desc(row.pairedAt)])).get();
    return rows
        .map(
          (row) => PairedDesktop(
            deviceId: row.deviceId,
            name: row.name,
            platform: row.platform,
            pairedAt: row.pairedAt,
          ),
        )
        .toList(growable: false);
  }

  Future<PairedDesktop?> findDesktop(String deviceId) async {
    final row = await (_db.select(
      _db.remotePairedDesktopRows,
    )..where((t) => t.deviceId.equals(deviceId))).getSingleOrNull();
    if (row == null) return null;
    return PairedDesktop(
      deviceId: row.deviceId,
      name: row.name,
      platform: row.platform,
      pairedAt: row.pairedAt,
    );
  }

  /// Upsert: re-pairing an already known desktop must not fail or duplicate.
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
