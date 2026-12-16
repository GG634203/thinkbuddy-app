import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:drift_dev/api/migrations_native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'generated_schema/schema.dart';
import 'generated_schema/schema_v8.dart' as v8;
import 'generated_schema/schema_v9.dart' as v9;

/// Schema 9 adds the remote-control tables (purely additive). Schema 10 adds
/// `online` and `last_seen_at` to `remote_paired_desktop_rows` (also purely
/// additive). The tests pin:
/// * v8 data survives all the way to v10;
/// * the three tables exist with exactly the documented columns;
/// * a v9 database with a paired desktop upgrades to v10 with the row intact,
///   `online = false` and `lastSeenAt = null`;
/// * the upgraded file validates against the v10 snapshot.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory workspace;
  late SchemaVerifier verifier;

  setUpAll(() {
    verifier = SchemaVerifier(GeneratedHelper());
  });

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp(
      'remote_schema_migration_',
    );
  });

  tearDown(() async {
    if (await workspace.exists()) await workspace.delete(recursive: true);
  });

  File databasePath() =>
      File('${workspace.path}/${AppDatabase.databaseFileName}');

  Future<void> checkpoint(File file) async {
    final raw = sqlite.sqlite3.open(file.path);
    try {
      raw.execute('PRAGMA wal_checkpoint(TRUNCATE);');
      raw.select('PRAGMA journal_mode = DELETE;');
    } finally {
      raw.close();
    }
  }

  /// A real v8 file with one conversation in it.
  Future<File> createV8Database() async {
    final file = databasePath();
    final database = v8.DatabaseAtV8(NativeDatabase(file));
    try {
      await database.customStatement('PRAGMA user_version = 8;');
      await database.customStatement(
        'INSERT INTO conversation_rows '
        '(id, title, created_at, updated_at, is_pinned, truncate_index, '
        'version_selections_json, last_summarized_message_count, '
        'chat_suggestions_json, last_memory_extracted_order) '
        "VALUES ('conv-1', 'Before schema 9', 1, 2, 0, -1, '{}', 0, '[]', -1);",
      );
    } finally {
      await database.close();
    }
    await checkpoint(file);
    return file;
  }

  /// A real v9 file with one paired desktop (and no online/last_seen_at yet).
  Future<File> createV9Database() async {
    final file = databasePath();
    final database = v9.DatabaseAtV9(NativeDatabase(file));
    try {
      await database.customStatement('PRAGMA user_version = 9;');
      await database.customStatement(
        'INSERT INTO remote_paired_desktop_rows '
        '(device_id, name, platform, paired_at) '
        "VALUES ('m_desktop', '办公室台式', 'windows', 1700000000000);",
      );
    } finally {
      await database.close();
    }
    await checkpoint(file);
    return file;
  }

  List<String> columnsOf(File file, String table) {
    final raw = sqlite.sqlite3.open(file.path, mode: sqlite.OpenMode.readOnly);
    try {
      return raw
          .select('PRAGMA table_info($table);')
          .map((row) => row['name'] as String)
          .toList(growable: false);
    } finally {
      raw.close();
    }
  }

  bool tableExists(File file, String table) {
    final raw = sqlite.sqlite3.open(file.path, mode: sqlite.OpenMode.readOnly);
    try {
      return raw
          .select(
            "SELECT name FROM sqlite_master WHERE type='table' AND name=?;",
            [table],
          )
          .isNotEmpty;
    } finally {
      raw.close();
    }
  }

  test('v8 upgrades to the current schema and keeps existing rows', () async {
    final file = await createV8Database();

    final outcome = await ChatDatabaseRepository.migrateInstalledDatabase(file);

    expect(outcome.fromVersion, 8);
    expect(outcome.toVersion, AppDatabase.currentSchemaVersion);
    expect(outcome.upgraded, isTrue);

    final raw = sqlite.sqlite3.open(file.path, mode: sqlite.OpenMode.readOnly);
    try {
      expect(raw.userVersion, AppDatabase.currentSchemaVersion);
      final titles = raw.select('SELECT title FROM conversation_rows;');
      expect(titles, hasLength(1));
      expect(titles.single['title'], 'Before schema 9');
    } finally {
      raw.close();
    }
  });

  test(
    'the three remote-control tables have the documented v10 columns',
    () async {
      final file = await createV8Database();
      await ChatDatabaseRepository.migrateInstalledDatabase(file);

      expect(tableExists(file, 'remote_paired_desktop_rows'), isTrue);
      expect(columnsOf(file, 'remote_paired_desktop_rows'), <String>[
        'device_id',
        'name',
        'platform',
        'paired_at',
        'online',
        'last_seen_at',
      ]);

      expect(tableExists(file, 'remote_turn_cursor_rows'), isTrue);
      expect(columnsOf(file, 'remote_turn_cursor_rows'), <String>[
        'turn_id',
        'device_id',
        'last_seq',
        'session_id',
        'updated_at',
      ]);

      expect(tableExists(file, 'remote_outbox_rows'), isTrue);
      expect(columnsOf(file, 'remote_outbox_rows'), <String>[
        'command_id',
        'device_id',
        'frame_json',
        'created_at',
        'acked',
      ]);
    },
  );

  test(
    'v9 upgrades to v10: paired desktop survives, online=false, '
    'lastSeenAt=null',
    () async {
      final file = await createV9Database();

      final outcome = await ChatDatabaseRepository.migrateInstalledDatabase(
        file,
      );

      expect(outcome.fromVersion, 9);
      expect(outcome.toVersion, 10);
      expect(outcome.upgraded, isTrue);

      final raw = sqlite.sqlite3.open(
        file.path,
        mode: sqlite.OpenMode.readOnly,
      );
      try {
        expect(raw.userVersion, 10);
        final rows = raw.select(
          'SELECT device_id, name, platform, paired_at, online, '
          'last_seen_at FROM remote_paired_desktop_rows;',
        );
        expect(rows, hasLength(1));
        final row = rows.single;
        expect(row['device_id'], 'm_desktop');
        expect(row['name'], '办公室台式');
        expect(row['platform'], 'windows');
        expect(row['paired_at'], 1700000000000);
        expect(row['online'], 0);
        expect(row['last_seen_at'], isNull);
      } finally {
        raw.close();
      }

      // The upgraded file must also read back through the live database with
      // the Dart-level defaults applied.
      final database = AppDatabase(NativeDatabase(file));
      try {
        final desktop = await database
            .select(database.remotePairedDesktopRows)
            .getSingle();
        expect(desktop.deviceId, 'm_desktop');
        expect(desktop.online, isFalse);
        expect(desktop.lastSeenAt, isNull);
      } finally {
        await database.close();
      }
    },
  );

  test('the upgraded file validates against the v10 snapshot', () async {
    final file = await createV9Database();
    await ChatDatabaseRepository.migrateInstalledDatabase(file);

    final database = AppDatabase(NativeDatabase(file));
    try {
      await verifier.migrateAndValidate(
        database,
        AppDatabase.currentSchemaVersion,
        options: const ValidationOptions(validateDropped: true),
      );
    } finally {
      await database.close();
    }
  });

  test('a fresh v10 database can store and resume a turn', () async {
    final file = databasePath();
    final database = AppDatabase(NativeDatabase(file));
    try {
      await database
          .into(database.remotePairedDesktopRows)
          .insert(
            RemotePairedDesktopRowsCompanion.insert(
              deviceId: 'm_desktop',
              name: const Value('办公室台式'),
              platform: const Value('windows'),
              pairedAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
            ),
          );
      await database
          .into(database.remoteTurnCursorRows)
          .insert(
            RemoteTurnCursorRowsCompanion.insert(
              turnId: 't_1',
              deviceId: 'm_desktop',
              lastSeq: 41,
              sessionId: const Value('s_1'),
              updatedAt: DateTime.fromMillisecondsSinceEpoch(1700000001000),
            ),
          );

      final cursor = await database
          .select(database.remoteTurnCursorRows)
          .getSingle();
      // 41 is what resume must send as after_seq (exclusive upstream).
      expect(cursor.lastSeq, 41);
      expect(cursor.sessionId, 's_1');

      final desktop = await database
          .select(database.remotePairedDesktopRows)
          .getSingle();
      expect(desktop.online, isFalse);
      expect(desktop.lastSeenAt, isNull);
    } finally {
      await database.close();
    }
  });
}
