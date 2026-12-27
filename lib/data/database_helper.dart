import 'dart:math' show sqrt;
import 'package:flutter/foundation.dart'
    show
        ValueListenable,
        ValueNotifier,
        kIsWeb,
        listEquals,
        setEquals,
        visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';
import 'package:uuid/uuid.dart';
import '../models/task.dart';
import '../models/task_relationship.dart';
import 'todays_five_pin_helper.dart' show maxSlots;
import '../models/task_schedule.dart';
import 'xp_config.dart';
import '../platform/platform_utils.dart'
    if (dart.library.io) '../platform/platform_utils_native.dart' as platform;

/// Normalization data for fair Today's 5 selection across root categories.
class NormalizationData {
  /// leafId → 1/sqrt(N) where N = leaf count under that task's root(s)
  final Map<int, double> normFactors;
  /// leafId → set of root ancestor IDs
  final Map<int, Set<int>> leafToRoots;
  NormalizationData(this.normFactors, this.leafToRoots);
}

/// Data holder for Today's 5 state loaded from / saved to the DB.
class TodaysFiveData {
  final String date;
  final List<int> taskIds;
  final Set<int> completedIds;
  final Set<int> workedOnIds;
  final Set<int> pinnedIds;

  const TodaysFiveData({
    required this.date,
    required this.taskIds,
    required this.completedIds,
    required this.workedOnIds,
    this.pinnedIds = const {},
  });
}

const _uuid = Uuid();

class DatabaseHelper {
  static final DatabaseHelper _instance = DatabaseHelper._internal();
  factory DatabaseHelper() => _instance;
  DatabaseHelper._internal();

  Future<Database>? _dbFuture;

  /// Override in tests to use inMemoryDatabasePath instead of the real DB.
  @visibleForTesting
  static String? testDatabasePath;

  Future<Database> get database {
    _dbFuture ??= _initDatabase();
    return _dbFuture!;
  }

  Future<Database> _initDatabase() async {
    final String path;
    if (testDatabasePath != null) {
      path = testDatabasePath!;
    } else if (kIsWeb) {
      // On web, sqflite_ffi_web uses IndexedDB — just use a simple name.
      path = 'task_roulette.db';
    } else {
      path = await platform.resolveDatabasePath();

      // Migrate from old location (.dart_tool/sqflite_common_ffi/databases/)
      // which gets wiped by flutter clean.
      if (!platform.fileExistsSync(path)) {
        final oldPath = join(
          await getDatabasesPath(),
          'task_roulette.db',
        );
        if (platform.fileExistsSync(oldPath)) {
          await platform.copyFile(oldPath, path);
        }
      }
    }

    return openDatabase(
      path,
      version: _dbVersion,
      onConfigure: (db) async {
        await db.execute('PRAGMA foreign_keys = ON');
      },
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE tasks (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            completed_at INTEGER,
            started_at INTEGER,
            url TEXT,
            skipped_at INTEGER,
            priority INTEGER NOT NULL DEFAULT 0,
            difficulty INTEGER NOT NULL DEFAULT 0, -- vestigial: was quick-task flag, no longer in Task model or UI
            last_worked_at INTEGER,
            repeat_interval TEXT,
            next_due_at INTEGER,
            sync_id TEXT,
            updated_at INTEGER,
            sync_status TEXT NOT NULL DEFAULT 'synced',
            is_someday INTEGER NOT NULL DEFAULT 0,
            is_schedule_override INTEGER NOT NULL DEFAULT 0,
            is_inbox INTEGER NOT NULL DEFAULT 0,
            deadline TEXT,
            deadline_type TEXT NOT NULL DEFAULT 'due_by',
            is_starred INTEGER NOT NULL DEFAULT 0,
            star_order INTEGER
          )
        ''');
        await db.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_tasks_sync_id ON tasks(sync_id)');
        await db.execute('''
          CREATE TABLE task_relationships (
            parent_id INTEGER NOT NULL,
            child_id INTEGER NOT NULL,
            PRIMARY KEY (parent_id, child_id),
            FOREIGN KEY (parent_id) REFERENCES tasks(id) ON DELETE CASCADE,
            FOREIGN KEY (child_id) REFERENCES tasks(id) ON DELETE CASCADE
          )
        ''');
        // PERFORMANCE: indices speed up JOIN/WHERE on task_relationships
        await db.execute('CREATE INDEX idx_task_relationships_parent_id ON task_relationships(parent_id)');
        await db.execute('CREATE INDEX idx_task_relationships_child_id ON task_relationships(child_id)');
        await db.execute('''
          CREATE TABLE task_dependencies (
            task_id INTEGER NOT NULL,
            depends_on_id INTEGER NOT NULL,
            PRIMARY KEY (task_id, depends_on_id),
            FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE CASCADE,
            FOREIGN KEY (depends_on_id) REFERENCES tasks(id) ON DELETE CASCADE
          )
        ''');
        await db.execute('CREATE INDEX idx_task_dependencies_task_id ON task_dependencies(task_id)');
        await db.execute('CREATE INDEX idx_task_dependencies_depends_on_id ON task_dependencies(depends_on_id)');
        await db.execute('''
          CREATE TABLE sync_queue (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            entity_type TEXT NOT NULL,
            action TEXT NOT NULL,
            key1 TEXT NOT NULL,
            key2 TEXT NOT NULL,
            created_at INTEGER NOT NULL
          )
        ''');
        await db.execute('''
          CREATE TABLE todays_five_state (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            date TEXT NOT NULL,
            task_id INTEGER NOT NULL,
            is_completed INTEGER NOT NULL DEFAULT 0,
            is_worked_on INTEGER NOT NULL DEFAULT 0,
            sort_order INTEGER NOT NULL DEFAULT 0,
            is_pinned INTEGER NOT NULL DEFAULT 0
          )
        ''');
        await db.execute('CREATE INDEX idx_todays_five_state_date ON todays_five_state(date)');
        await db.execute('''
          CREATE TABLE todays_five_deadline_suppressed (
            date TEXT NOT NULL,
            task_id INTEGER NOT NULL,
            PRIMARY KEY (date, task_id)
          )
        ''');
        await db.execute('''
          CREATE TABLE task_schedules (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            task_id INTEGER NOT NULL,
            schedule_type TEXT NOT NULL,
            day_of_week INTEGER,
            sync_id TEXT,
            updated_at INTEGER,
            FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE CASCADE
          )
        ''');
        await db.execute('CREATE INDEX idx_task_schedules_task_id ON task_schedules(task_id)');
        await db.execute('CREATE UNIQUE INDEX idx_task_schedules_sync_id ON task_schedules(sync_id)');
        await db.execute('''
          CREATE TABLE xp_events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            event_type TEXT NOT NULL,
            xp_amount INTEGER NOT NULL,
            task_id INTEGER,
            date TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            sync_id TEXT,
            FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE SET NULL
          )
        ''');
        await db.execute('CREATE INDEX idx_xp_events_date ON xp_events(date)');
        await db.execute('CREATE INDEX idx_xp_events_event_type ON xp_events(event_type)');
        await db.execute('CREATE UNIQUE INDEX idx_xp_events_sync_id ON xp_events(sync_id)');
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await db.execute('ALTER TABLE tasks ADD COLUMN completed_at INTEGER');
        }
        if (oldVersion < 3) {
          await db.execute('ALTER TABLE tasks ADD COLUMN started_at INTEGER');
        }
        if (oldVersion < 4) {
          await db.execute('ALTER TABLE tasks ADD COLUMN url TEXT');
        }
        if (oldVersion < 5) {
          await db.execute('ALTER TABLE tasks ADD COLUMN skipped_at INTEGER');
        }
        if (oldVersion < 6) {
          await db.execute('ALTER TABLE tasks ADD COLUMN priority INTEGER NOT NULL DEFAULT 1');
          await db.execute('ALTER TABLE tasks ADD COLUMN difficulty INTEGER NOT NULL DEFAULT 1');
          // PERFORMANCE: indices speed up JOIN/WHERE on task_relationships
          await db.execute('CREATE INDEX IF NOT EXISTS idx_task_relationships_parent_id ON task_relationships(parent_id)');
          await db.execute('CREATE INDEX IF NOT EXISTS idx_task_relationships_child_id ON task_relationships(child_id)');
        }
        if (oldVersion < 7) {
          await db.execute('''
            CREATE TABLE task_dependencies (
              task_id INTEGER NOT NULL,
              depends_on_id INTEGER NOT NULL,
              PRIMARY KEY (task_id, depends_on_id),
              FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE CASCADE,
              FOREIGN KEY (depends_on_id) REFERENCES tasks(id) ON DELETE CASCADE
            )
          ''');
          await db.execute('CREATE INDEX idx_task_dependencies_task_id ON task_dependencies(task_id)');
          await db.execute('CREATE INDEX idx_task_dependencies_depends_on_id ON task_dependencies(depends_on_id)');
        }
        // Track whether priority/difficulty columns were freshly added (no old
        // data to remap) vs already present (need value migration).
        var columnsJustAdded = false;
        if (oldVersion < 8) {
          // Columns were added to the v6 onCreate retroactively, so DBs at v6/v7
          // won't have them. Add if missing before the UPDATE.
          final cols = await db.rawQuery('PRAGMA table_info(tasks)');
          final colNames = cols.map((c) => c['name'] as String).toSet();
          columnsJustAdded = !colNames.contains('priority');
          if (columnsJustAdded) {
            await db.execute('ALTER TABLE tasks ADD COLUMN priority INTEGER NOT NULL DEFAULT 0');
            await db.execute('ALTER TABLE tasks ADD COLUMN difficulty INTEGER NOT NULL DEFAULT 0');
          } else {
            // Remap 3-level priority (0=Low,1=Medium,2=High) to 2-level (0=Normal,1=High)
            await db.execute('UPDATE tasks SET priority = CASE WHEN priority >= 2 THEN 1 ELSE 0 END');
          }
        }
        if (oldVersion < 9 && !columnsJustAdded) {
          // Reinterpret difficulty: old Easy(0)→quick(1), old Medium(1)/Hard(2)→normal(0)
          // Skip if columns were just added — defaults are already correct (0 = Normal).
          await db.execute('UPDATE tasks SET difficulty = CASE WHEN difficulty = 0 THEN 1 ELSE 0 END');
        }
        if (oldVersion < 10) {
          await db.execute('ALTER TABLE tasks ADD COLUMN last_worked_at INTEGER');
        }
        if (oldVersion < 11) {
          await db.execute('ALTER TABLE tasks ADD COLUMN repeat_interval TEXT');
          await db.execute('ALTER TABLE tasks ADD COLUMN next_due_at INTEGER');
        }
        if (oldVersion < 12) {
          await db.execute('ALTER TABLE tasks ADD COLUMN sync_id TEXT');
          await db.execute('ALTER TABLE tasks ADD COLUMN updated_at INTEGER');
          await db.execute("ALTER TABLE tasks ADD COLUMN sync_status TEXT NOT NULL DEFAULT 'synced'");
          await db.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_tasks_sync_id ON tasks(sync_id)');
          await db.execute('''
            CREATE TABLE IF NOT EXISTS sync_queue (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              entity_type TEXT NOT NULL,
              action TEXT NOT NULL,
              key1 TEXT NOT NULL,
              key2 TEXT NOT NULL,
              created_at INTEGER NOT NULL
            )
          ''');
          // Generate UUIDs for all existing tasks
          final existing = await db.rawQuery('SELECT id FROM tasks');
          final now = DateTime.now().millisecondsSinceEpoch;
          for (final row in existing) {
            await db.update(
              'tasks',
              {'sync_id': _uuid.v4(), 'updated_at': now},
              where: 'id = ?',
              whereArgs: [row['id']],
            );
          }
        }
        if (oldVersion < 13) {
          await db.execute('''
            CREATE TABLE todays_five_state (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              date TEXT NOT NULL,
              task_id INTEGER NOT NULL,
              is_completed INTEGER NOT NULL DEFAULT 0,
              is_worked_on INTEGER NOT NULL DEFAULT 0,
              sort_order INTEGER NOT NULL DEFAULT 0
            )
          ''');
          await db.execute('CREATE INDEX idx_todays_five_state_date ON todays_five_state(date)');
        }
        if (oldVersion < 14) {
          await db.execute('ALTER TABLE todays_five_state ADD COLUMN is_pinned INTEGER NOT NULL DEFAULT 0');
        }
        if (oldVersion < 15) {
          await db.execute('ALTER TABLE tasks ADD COLUMN is_someday INTEGER NOT NULL DEFAULT 0');
          await db.execute('''
            CREATE TABLE task_schedules (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              task_id INTEGER NOT NULL,
              schedule_type TEXT NOT NULL,
              day_of_week INTEGER,
              specific_date TEXT,
              sync_id TEXT,
              updated_at INTEGER,
              FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE CASCADE
            )
          ''');
          await db.execute('CREATE INDEX idx_task_schedules_task_id ON task_schedules(task_id)');
          await db.execute('CREATE INDEX idx_task_schedules_specific_date ON task_schedules(specific_date)');
          await db.execute('CREATE UNIQUE INDEX idx_task_schedules_sync_id ON task_schedules(sync_id)');
        }
        if (oldVersion < 16) {
          await db.execute('ALTER TABLE tasks ADD COLUMN is_schedule_override INTEGER NOT NULL DEFAULT 0');
        }
        if (oldVersion < 17) {
          // Repair: task_schedules was added to the v15 block after v1.1.6
          // shipped, so DBs that upgraded through v1.1.6 never got this table.
          await db.execute('''
            CREATE TABLE IF NOT EXISTS task_schedules (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              task_id INTEGER NOT NULL,
              schedule_type TEXT NOT NULL,
              day_of_week INTEGER,
              specific_date TEXT,
              sync_id TEXT,
              updated_at INTEGER,
              FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE CASCADE
            )
          ''');
          await db.execute('CREATE INDEX IF NOT EXISTS idx_task_schedules_task_id ON task_schedules(task_id)');
          await db.execute('CREATE INDEX IF NOT EXISTS idx_task_schedules_specific_date ON task_schedules(specific_date)');
          await db.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_task_schedules_sync_id ON task_schedules(sync_id)');
        }
        if (oldVersion < 18) {
          await db.execute('ALTER TABLE tasks ADD COLUMN is_inbox INTEGER NOT NULL DEFAULT 0');
        }
        if (oldVersion < 19) {
          // Note: version 19 was used by the starred-tasks feature on another branch.
          // On DBs that went through that branch, this is a no-op (they already have
          // is_starred/star_order but not deadline — handled in v20 below).
        }
        if (oldVersion < 20) {
          // Add deadline column if missing (safe: ALTER TABLE ADD COLUMN is a no-op check)
          final cols = await db.rawQuery('PRAGMA table_info(tasks)');
          final colNames = cols.map((c) => c['name'] as String).toSet();
          if (!colNames.contains('deadline')) {
            await db.execute('ALTER TABLE tasks ADD COLUMN deadline TEXT');
          }
        }
        if (oldVersion < 21) {
          final cols21 = await db.rawQuery('PRAGMA table_info(tasks)');
          final colNames21 = cols21.map((c) => c['name'] as String).toSet();
          if (!colNames21.contains('deadline_type')) {
            await db.execute("ALTER TABLE tasks ADD COLUMN deadline_type TEXT NOT NULL DEFAULT 'due_by'");
          }
        }
        if (oldVersion < 22) {
          final cols = await db.rawQuery('PRAGMA table_info(tasks)');
          final colNames = cols.map((c) => c['name'] as String).toSet();
          if (!colNames.contains('is_starred')) {
            await db.execute('ALTER TABLE tasks ADD COLUMN is_starred INTEGER NOT NULL DEFAULT 0');
          }
          if (!colNames.contains('star_order')) {
            await db.execute('ALTER TABLE tasks ADD COLUMN star_order INTEGER');
          }
        }
        if (oldVersion < 23) {
          await db.execute('''
            CREATE TABLE IF NOT EXISTS todays_five_deadline_suppressed (
              date TEXT NOT NULL,
              task_id INTEGER NOT NULL,
              PRIMARY KEY (date, task_id)
            )
          ''');
        }
        if (oldVersion < 24) {
          await db.execute('''
            CREATE TABLE IF NOT EXISTS xp_events (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              event_type TEXT NOT NULL,
              xp_amount INTEGER NOT NULL,
              task_id INTEGER,
              date TEXT NOT NULL,
              created_at INTEGER NOT NULL,
              sync_id TEXT,
              FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE SET NULL
            )
          ''');
          await db.execute('CREATE INDEX IF NOT EXISTS idx_xp_events_date ON xp_events(date)');
          await db.execute('CREATE INDEX IF NOT EXISTS idx_xp_events_event_type ON xp_events(event_type)');
          await db.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_xp_events_sync_id ON xp_events(sync_id)');
        }
      },
    );
  }

  /// Returns the path to the current database file.
  Future<String> getDatabasePath() async {
    if (testDatabasePath != null) return testDatabasePath!;
    if (kIsWeb) return 'task_roulette.db';
    return platform.resolveDatabasePath();
  }

  static const _maxBackupSizeBytes = 100 * 1024 * 1024; // 100 MB
  static const _dbVersion = 24;
  static const _expectedTables = ['tasks', 'task_relationships', 'task_dependencies'];

  /// Validates that [sourcePath] is a valid TaskRoulette backup.
  /// Checks: file size, required tables, no triggers/views, schema version.
  /// Throws [FormatException] if validation fails.
  Future<void> _validateBackup(String sourcePath) async {
    // Check file size
    final fileSize = await platform.fileSize(sourcePath);
    if (fileSize > _maxBackupSizeBytes) {
      throw const FormatException('Backup file is too large (max 100 MB)');
    }

    Database? testDb;
    try {
      testDb = await openDatabase(sourcePath, readOnly: true);

      // Check all expected tables exist
      for (final table in _expectedTables) {
        final result = await testDb.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table' AND name=?",
          [table],
        );
        if (result.isEmpty) {
          throw FormatException('Not a valid TaskRoulette backup (missing $table)');
        }
      }

      // Check schema version is compatible
      final versionResult = await testDb.rawQuery('PRAGMA user_version');
      final version = versionResult.first.values.first as int;
      if (version < 1 || version > _dbVersion) {
        throw FormatException(
          'Incompatible backup version ($version). This app supports versions 1-$_dbVersion.',
        );
      }

      // Reject databases with triggers or views (potential tampering)
      final dangerous = await testDb.rawQuery(
        "SELECT name FROM sqlite_master WHERE type IN ('trigger', 'view')",
      );
      if (dangerous.isNotEmpty) {
        throw const FormatException('Backup contains unexpected database objects');
      }
    } on DatabaseException {
      throw const FormatException('Not a valid database file');
    } finally {
      await testDb?.close();
    }
  }

  /// Validates [sourcePath], then closes the current DB, copies source over
  /// it, and clears the cached instance so the next access reopens fresh.
  /// Throws [FormatException] if the file is not a valid backup.
  Future<void> importDatabase(String sourcePath) async {
    await _validateBackup(sourcePath);
    final dbPath = await getDatabasePath();
    // Create safety backup before overwriting
    if (await platform.fileExists(dbPath)) {
      await platform.copyFile(dbPath, '$dbPath.bak');
    }
    if (_dbFuture != null) {
      final db = await _dbFuture!;
      await db.close();
    }
    _dbFuture = null;
    await platform.copyFile(sourcePath, dbPath);
  }

  @visibleForTesting
  Future<void> reset() async {
    if (_dbFuture != null) {
      final db = await _dbFuture!;
      await db.close();
    }
    _dbFuture = null;
  }

  /// Returns a map with `updated_at` and `sync_status` set for dirty tracking.
  static Map<String, dynamic> _dirtyFields() => {
    'updated_at': DateTime.now().millisecondsSinceEpoch,
    'sync_status': 'pending',
  };

  /// Enqueues sync_queue entries for dependency add/remove operations.
  /// Used by completeTask/skipTask (remove) and uncompleteTask/unskipTask (add)
  /// to ensure dependency mutations propagate to Firestore.
  Future<void> _enqueueDependencySyncEntries(
    dynamic txn,
    List<({int taskId, int dependsOnId})> deps,
    String action,
  ) async {
    // Collect all unique task IDs to look up sync_ids in one query.
    final allIds = <int>{};
    for (final dep in deps) {
      allIds.add(dep.taskId);
      allIds.add(dep.dependsOnId);
    }
    final placeholders = List.filled(allIds.length, '?').join(',');
    final rows = await txn.rawQuery(
      'SELECT id, sync_id FROM tasks WHERE id IN ($placeholders)',
      allIds.toList(),
    );
    final syncIds = <int, String>{};
    for (final r in rows) {
      final sid = r['sync_id'] as String?;
      if (sid != null) syncIds[r['id'] as int] = sid;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final dep in deps) {
      if (syncIds.containsKey(dep.taskId) && syncIds.containsKey(dep.dependsOnId)) {
        await txn.insert('sync_queue', {
          'entity_type': 'dependency',
          'action': action,
          'key1': syncIds[dep.taskId],
          'key2': syncIds[dep.dependsOnId],
          'created_at': now,
        });
      }
    }
  }

  /// Shared conversion: maps DB rows to Task objects.
  static List<Task> _tasksFromMaps(List<Map<String, Object?>> maps) {
    return maps.map((m) => Task.fromMap(m)).toList();
  }

  /// Shared conversion: groups parent-name rows into a map of childId → names.
  static Map<int, List<String>> _parentNamesFromRows(
      List<Map<String, Object?>> rows) {
    final result = <int, List<String>>{};
    for (final row in rows) {
      final childId = row['child_id'] as int;
      final parentName = row['parent_name'] as String;
      result.putIfAbsent(childId, () => []).add(parentName);
    }
    return result;
  }

  Future<int> insertTask(Task task) async {
    final db = await database;
    final map = task.toMap();
    map['sync_id'] ??= _uuid.v4();
    map.addAll(_dirtyFields());
    return db.insert('tasks', map);
  }

  /// Inserts multiple tasks in a single transaction.
  /// If [parentId] is non-null, each task is added as a child of that parent.
  /// Inserts a batch of tasks under [parentId] (or at root if null) and
  /// returns the inserted row IDs in input order — callers (e.g. the Starred
  /// brain-dump pin transfer) need the new IDs to act on the created tasks.
  Future<List<int>> insertTasksBatch(List<Task> tasks, int? parentId) async {
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final insertedIds = <int>[];
    await db.transaction((txn) async {
      String? parentSyncId;
      if (parentId != null) {
        final parentRow = await txn.query('tasks', columns: ['sync_id'], where: 'id = ?', whereArgs: [parentId]);
        parentSyncId = parentRow.firstOrNull?['sync_id'] as String?;
      }
      for (final task in tasks) {
        final map = task.toMap();
        final childSyncId = _uuid.v4();
        map['sync_id'] ??= childSyncId;
        map['updated_at'] = now;
        map['sync_status'] = 'pending';
        final id = await txn.insert('tasks', map);
        insertedIds.add(id);
        if (parentId != null) {
          await txn.insert('task_relationships', {
            'parent_id': parentId,
            'child_id': id,
          });
          if (parentSyncId != null) {
            await txn.insert('sync_queue', {
              'entity_type': 'relationship',
              'action': 'add',
              'key1': parentSyncId,
              'key2': map['sync_id'],
              'created_at': now,
            });
          }
        }
      }
    });
    return insertedIds;
  }

  /// Inserts a task and links it to every id in [parentIds] — task row, all
  /// relationship edges, and their sync-queue entries — in ONE transaction, so
  /// a crash can't leave an orphan or partially-parented task. Returns the id.
  //
  // CR-fix R-10: addTask() previously ran insertTask() in its own transaction
  // and then a SEPARATE addRelationship() transaction per parent, so the task
  // row and its edges were not one atomic unit. A brand-new task can't form a
  // cycle, so (unlike addRelationship's callers) no hasPath check is needed.
  Future<int> insertTaskWithParents(Task task, List<int> parentIds) async {
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    return await db.transaction((txn) async {
      final map = task.toMap();
      map['sync_id'] ??= _uuid.v4();
      map['updated_at'] = now;
      map['sync_status'] = 'pending';
      final childSyncId = map['sync_id'] as String;
      final childId = await txn.insert('tasks', map);
      if (parentIds.isNotEmpty) {
        // Resolve parent sync_ids in one query for the sync-queue enqueue.
        final placeholders = parentIds.map((_) => '?').join(',');
        final rows = await txn.rawQuery(
            'SELECT id, sync_id FROM tasks WHERE id IN ($placeholders)',
            parentIds);
        final parentSyncIds = <int, String>{};
        for (final r in rows) {
          final sid = r['sync_id'] as String?;
          if (sid != null) parentSyncIds[r['id'] as int] = sid;
        }
        final seen = <int>{};
        for (final parentId in parentIds) {
          if (!seen.add(parentId)) continue; // de-dupe repeated parents
          await txn.insert('task_relationships', {
            'parent_id': parentId,
            'child_id': childId,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
          final parentSyncId = parentSyncIds[parentId];
          if (parentSyncId != null) {
            await txn.insert('sync_queue', {
              'entity_type': 'relationship',
              'action': 'add',
              'key1': parentSyncId,
              'key2': childSyncId,
              'created_at': now,
            });
          }
        }
      }
      return childId;
    });
  }

  Future<void> addRelationship(int parentId, int childId) async {
    final db = await database;
    await db.transaction((txn) async {
      // CR-fix M-45: was the default 'abort' conflict algorithm — re-inserting
      // an existing (parent_id, child_id) edge threw a UNIQUE-constraint error.
      // Callers only run the hasPath cycle check (which is false for an
      // already-existing edge), so a future caller re-adding an edge would
      // crash (inconsistent with moveTask/fileTask, which pre-check). Ignore
      // makes it a no-op, and we skip the redundant sync 'add' enqueue below
      // when nothing was actually inserted.
      final inserted = await txn.insert('task_relationships', {
        'parent_id': parentId,
        'child_id': childId,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      if (inserted == 0) return;
      final rows = await txn.rawQuery(
        'SELECT id, sync_id FROM tasks WHERE id IN (?, ?)', [parentId, childId]);
      final syncIds = <int, String>{};
      for (final r in rows) {
        final sid = r['sync_id'] as String?;
        if (sid != null) syncIds[r['id'] as int] = sid;
      }
      if (syncIds.containsKey(parentId) && syncIds.containsKey(childId)) {
        await txn.insert('sync_queue', {
          'entity_type': 'relationship',
          'action': 'add',
          'key1': syncIds[parentId],
          'key2': syncIds[childId],
          'created_at': DateTime.now().millisecondsSinceEpoch,
        });
      }
    });
  }

  Future<List<Task>> getRootTasks() async {
    final db = await database;
    final maps = await db.rawQuery('''
      SELECT t.* FROM tasks t
      WHERE t.id NOT IN (
        SELECT child_id FROM task_relationships
      )
      AND t.completed_at IS NULL
      AND t.skipped_at IS NULL
      ORDER BY t.priority DESC, t.created_at ASC
    ''');
    return _tasksFromMaps(maps);
  }

  Future<List<int>> getRootTaskIds() async {
    final db = await database;
    final maps = await db.rawQuery('''
      SELECT id FROM tasks
      WHERE id NOT IN (
        SELECT child_id FROM task_relationships
      )
      AND completed_at IS NULL
      AND skipped_at IS NULL
    ''');
    return maps.map((m) => m['id'] as int).toList();
  }

  Future<List<Task>> getChildren(int parentId) async {
    final db = await database;
    final maps = await db.rawQuery('''
      SELECT t.* FROM tasks t
      INNER JOIN task_relationships tr ON t.id = tr.child_id
      WHERE tr.parent_id = ?
      AND t.completed_at IS NULL
      AND t.skipped_at IS NULL
      ORDER BY t.priority DESC, t.created_at ASC
    ''', [parentId]);
    return _tasksFromMaps(maps);
  }

  /// [getChildren] for every id in [parentIds] in one query, keyed by parent
  /// id. Each list keeps [getChildren]'s order; a parent with no active child
  /// is absent from the map.
  Future<Map<int, List<Task>>> getChildrenOfParents(List<int> parentIds) async {
    if (parentIds.isEmpty) return {};
    final db = await database;
    final placeholders = parentIds.map((_) => '?').join(',');
    final maps = await db.rawQuery('''
      SELECT t.*, tr.parent_id AS rel_parent_id FROM tasks t
      INNER JOIN task_relationships tr ON t.id = tr.child_id
      WHERE tr.parent_id IN ($placeholders)
      AND t.completed_at IS NULL
      AND t.skipped_at IS NULL
      ORDER BY t.priority DESC, t.created_at ASC
    ''', parentIds);
    final result = <int, List<Task>>{};
    for (final row in maps) {
      result
          .putIfAbsent(row['rel_parent_id'] as int, () => [])
          .add(Task.fromMap(row));
    }
    return result;
  }

  /// Number of active (not completed, not skipped) children of each id in
  /// [taskIds], in one query. An id with no active child is absent.
  Future<Map<int, int>> getActiveChildCounts(List<int> taskIds) async {
    if (taskIds.isEmpty) return {};
    final db = await database;
    final placeholders = taskIds.map((_) => '?').join(',');
    final rows = await db.rawQuery('''
      SELECT tr.parent_id, COUNT(*) AS n FROM task_relationships tr
      INNER JOIN tasks t ON t.id = tr.child_id
      WHERE tr.parent_id IN ($placeholders)
      AND t.completed_at IS NULL
      AND t.skipped_at IS NULL
      GROUP BY tr.parent_id
    ''', taskIds);
    return {
      for (final row in rows) row['parent_id'] as int: row['n'] as int,
    };
  }

  Future<List<Task>> getParents(int childId) async {
    final db = await database;
    final maps = await db.rawQuery('''
      SELECT t.* FROM tasks t
      INNER JOIN task_relationships tr ON t.id = tr.parent_id
      WHERE tr.child_id = ?
      AND t.completed_at IS NULL
      AND t.skipped_at IS NULL
      ORDER BY t.created_at ASC
    ''', [childId]);
    return _tasksFromMaps(maps);
  }

  /// Returns archived (completed or skipped) parents of [childId].
  Future<List<Task>> getArchivedParents(int childId) async {
    final db = await database;
    final maps = await db.rawQuery('''
      SELECT t.* FROM tasks t
      INNER JOIN task_relationships tr ON t.id = tr.parent_id
      WHERE tr.child_id = ?
      AND (t.completed_at IS NOT NULL OR t.skipped_at IS NOT NULL)
      ORDER BY t.created_at ASC
    ''', [childId]);
    return _tasksFromMaps(maps);
  }

  /// Returns a path from root to the task's immediate parent using a single
  /// recursive CTE. Picks the first (min id) parent at each level for DAGs.
  /// Result is ordered root-first: [grandparent, parent].
  Future<List<Task>> getAncestorPath(int taskId) async {
    final db = await database;
    final maps = await db.rawQuery('''
      WITH RECURSIVE ancestors(id, depth) AS (
        SELECT MIN(parent_id), 1 FROM task_relationships WHERE child_id = ?
        UNION ALL
        SELECT (SELECT MIN(tr.parent_id) FROM task_relationships tr WHERE tr.child_id = a.id),
               a.depth + 1
        FROM ancestors a
        WHERE a.id IS NOT NULL
      )
      SELECT t.* FROM tasks t
      INNER JOIN ancestors a ON t.id = a.id
      ORDER BY a.depth DESC
    ''', [taskId]);
    return _tasksFromMaps(maps);
  }

  Future<Task?> getTaskById(int id) async {
    final db = await database;
    final maps = await db.query('tasks', where: 'id = ?', whereArgs: [id]);
    if (maps.isEmpty) return null;
    return Task.fromMap(maps.first);
  }

  Future<List<Task>> getAllTasks() async {
    final db = await database;
    final maps = await db.rawQuery('''
      SELECT * FROM tasks
      WHERE completed_at IS NULL
      AND skipped_at IS NULL
      ORDER BY created_at ASC
    ''');
    return _tasksFromMaps(maps);
  }

  /// Returns all leaf tasks (tasks with no children that are active).
  Future<List<Task>> getAllLeafTasks() async {
    final db = await database;
    final maps = await db.rawQuery('''
      SELECT t.* FROM tasks t
      WHERE t.completed_at IS NULL
      AND t.skipped_at IS NULL
      AND t.id NOT IN (
        SELECT DISTINCT tr.parent_id FROM task_relationships tr
        INNER JOIN tasks c ON tr.child_id = c.id
        WHERE c.completed_at IS NULL AND c.skipped_at IS NULL
      )
      ORDER BY t.created_at ASC
    ''');
    return _tasksFromMaps(maps);
  }

  /// Returns the root ancestors for each leaf task ID.
  /// Roots = ancestors that are not children in any relationship.
  /// Standalone root-leaves (not in any relationship) map to themselves.
  Future<Map<int, Set<int>>> getRootAncestorsForLeaves(List<int> leafIds) async {
    if (leafIds.isEmpty) return {};
    final db = await database;
    final result = <int, Set<int>>{};

    // Process in batches of 500 to stay under SQLite placeholder limit
    for (var i = 0; i < leafIds.length; i += 500) {
      final batch = leafIds.sublist(i, i + 500 > leafIds.length ? leafIds.length : i + 500);
      final placeholders = batch.map((_) => '?').join(',');
      final rows = await db.rawQuery('''
        WITH RECURSIVE all_ancestors(leaf_id, ancestor_id) AS (
          SELECT tr.child_id, tr.parent_id
          FROM task_relationships tr
          WHERE tr.child_id IN ($placeholders)
          UNION
          SELECT aa.leaf_id, tr.parent_id
          FROM all_ancestors aa
          INNER JOIN task_relationships tr ON aa.ancestor_id = tr.child_id
        )
        SELECT DISTINCT aa.leaf_id, aa.ancestor_id AS root_id
        FROM all_ancestors aa
        WHERE aa.ancestor_id NOT IN (SELECT child_id FROM task_relationships)
        AND aa.ancestor_id IN (
          SELECT id FROM tasks WHERE completed_at IS NULL AND skipped_at IS NULL
        )
      ''', batch);
      for (final row in rows) {
        final leafId = row['leaf_id'] as int;
        final rootId = row['root_id'] as int;
        result.putIfAbsent(leafId, () => <int>{}).add(rootId);
      }
    }

    // Standalone root-leaves: not found in any relationship → map to self
    for (final id in leafIds) {
      if (!result.containsKey(id)) {
        result[id] = {id};
      }
    }
    return result;
  }

  /// Returns the number of active leaf descendants for each root ID.
  /// Roots that are themselves leaves count as 1.
  Future<Map<int, int>> getLeafCountPerRoot(List<int> rootIds) async {
    if (rootIds.isEmpty) return {};
    final db = await database;
    final result = <int, int>{};

    for (var i = 0; i < rootIds.length; i += 500) {
      final batch = rootIds.sublist(i, i + 500 > rootIds.length ? rootIds.length : i + 500);
      final placeholders = batch.map((_) => '?').join(',');
      final rows = await db.rawQuery('''
        WITH RECURSIVE all_descendants(root_id, descendant_id) AS (
          SELECT tr.parent_id, tr.child_id
          FROM task_relationships tr WHERE tr.parent_id IN ($placeholders)
          UNION
          SELECT ad.root_id, tr.child_id
          FROM all_descendants ad
          INNER JOIN task_relationships tr ON ad.descendant_id = tr.parent_id
        )
        SELECT ad.root_id, COUNT(DISTINCT ad.descendant_id) AS leaf_count
        FROM all_descendants ad
        WHERE ad.descendant_id NOT IN (
          SELECT DISTINCT tr.parent_id FROM task_relationships tr
          INNER JOIN tasks c ON tr.child_id = c.id
          WHERE c.completed_at IS NULL AND c.skipped_at IS NULL
        )
        AND ad.descendant_id IN (
          SELECT id FROM tasks WHERE completed_at IS NULL AND skipped_at IS NULL
        )
        GROUP BY ad.root_id
      ''', batch);
      for (final row in rows) {
        result[row['root_id'] as int] = row['leaf_count'] as int;
      }
    }

    // Roots not found in CTE = they are themselves leaves (count 1)
    for (final id in rootIds) {
      result.putIfAbsent(id, () => 1);
    }
    return result;
  }

  /// Computes normalization factors for fair Today's 5 selection.
  /// Each leaf gets a factor of 1/sqrt(N) where N = leaf count under its
  /// root ancestor(s). Multi-parent tasks use the minimum N (most generous).
  Future<NormalizationData> getNormalizationData(List<int> leafIds) async {
    final leafToRoots = await getRootAncestorsForLeaves(leafIds);

    // Collect all unique root IDs
    final allRootIds = <int>{};
    for (final roots in leafToRoots.values) {
      allRootIds.addAll(roots);
    }

    final rootLeafCounts = await getLeafCountPerRoot(allRootIds.toList());

    // Compute norm factor per leaf: 1/sqrt(min leaf count across its roots)
    final normFactors = <int, double>{};
    for (final leafId in leafIds) {
      final roots = leafToRoots[leafId] ?? {leafId};
      final minCount = roots
          .map((r) => rootLeafCounts[r] ?? 1)
          .reduce((a, b) => a < b ? a : b);
      normFactors[leafId] = 1.0 / sqrt(minCount);
    }

    return NormalizationData(normFactors, leafToRoots);
  }

  /// Returns a map of task ID → list of parent names (for disambiguation).
  Future<Map<int, List<String>>> getParentNamesMap() async {
    final db = await database;
    final maps = await db.rawQuery('''
      SELECT tr.child_id, p.name AS parent_name
      FROM task_relationships tr
      INNER JOIN tasks p ON tr.parent_id = p.id
      WHERE p.completed_at IS NULL
      AND p.skipped_at IS NULL
      ORDER BY p.name ASC
    ''');
    return _parentNamesFromRows(maps);
  }

  /// Returns all archived tasks (completed or skipped), most recent first.
  Future<List<Task>> getArchivedTasks() async {
    final db = await database;
    final maps = await db.rawQuery('''
      SELECT * FROM tasks
      WHERE completed_at IS NOT NULL OR skipped_at IS NOT NULL
      ORDER BY COALESCE(completed_at, skipped_at) DESC
    ''');
    return _tasksFromMaps(maps);
  }

  /// Returns a map of task ID → list of parent names for the given task IDs.
  /// By default, excludes archived parents. Pass [includeArchived] = true to
  /// include them (e.g. for the completed tasks screen).
  Future<Map<int, List<String>>> getParentNamesForTaskIds(
    List<int> taskIds, {
    bool includeArchived = false,
  }) async {
    if (taskIds.isEmpty) return {};
    final db = await database;
    final placeholders = taskIds.map((_) => '?').join(',');
    final archivedFilter = includeArchived
        ? ''
        : 'AND p.completed_at IS NULL AND p.skipped_at IS NULL';
    final maps = await db.rawQuery('''
      SELECT tr.child_id, p.name AS parent_name
      FROM task_relationships tr
      INNER JOIN tasks p ON tr.parent_id = p.id
      WHERE tr.child_id IN ($placeholders)
      $archivedFilter
      ORDER BY p.name ASC
    ''', taskIds);
    return _parentNamesFromRows(maps);
  }

  /// Returns all relationships where both parent and child are non-completed.
  Future<List<TaskRelationship>> getAllRelationships() async {
    final db = await database;
    final maps = await db.rawQuery('''
      SELECT tr.parent_id, tr.child_id
      FROM task_relationships tr
      INNER JOIN tasks p ON tr.parent_id = p.id
      INNER JOIN tasks c ON tr.child_id = c.id
      WHERE p.completed_at IS NULL AND c.completed_at IS NULL
      AND p.skipped_at IS NULL AND c.skipped_at IS NULL
    ''');
    return maps.map((m) => TaskRelationship.fromMap(m)).toList();
  }

  // --- Inbox methods ---

  /// Returns active inbox tasks (not completed, not skipped), newest first.
  Future<List<Task>> getInboxTasks() async {
    final db = await database;
    final maps = await db.rawQuery('''
      SELECT * FROM tasks
      WHERE is_inbox = 1
      AND completed_at IS NULL
      AND skipped_at IS NULL
      ORDER BY created_at DESC
    ''');
    return _tasksFromMaps(maps);
  }

  /// Returns count of active inbox tasks.
  Future<int> getInboxCount() async {
    final db = await database;
    final result = await db.rawQuery('''
      SELECT COUNT(*) as cnt FROM tasks
      WHERE is_inbox = 1
      AND completed_at IS NULL
      AND skipped_at IS NULL
    ''');
    return result.first['cnt'] as int;
  }

  /// Clears the inbox flag on a task and marks it dirty for sync.
  Future<void> clearInboxFlag(int taskId) async {
    final db = await database;
    await db.update(
      'tasks',
      {'is_inbox': 0, ..._dirtyFields()},
      where: 'id = ?',
      whereArgs: [taskId],
    );
  }

  /// Sets the inbox flag on a task and marks it dirty for sync.
  Future<void> setInboxFlag(int taskId) async {
    final db = await database;
    await db.update(
      'tasks',
      {'is_inbox': 1, ..._dirtyFields()},
      where: 'id = ?',
      whereArgs: [taskId],
    );
  }

  /// Returns {parentId: mostRecentChildCreatedAt} for the given parent IDs.
  Future<Map<int, int>> getMostRecentChildCreatedAt(List<int> parentIds) async {
    if (parentIds.isEmpty) return {};
    final db = await database;
    final placeholders = parentIds.map((_) => '?').join(',');
    final rows = await db.rawQuery('''
      SELECT tr.parent_id, MAX(t.created_at) as max_created
      FROM task_relationships tr
      INNER JOIN tasks t ON tr.child_id = t.id
      WHERE tr.parent_id IN ($placeholders)
      AND t.completed_at IS NULL AND t.skipped_at IS NULL
      GROUP BY tr.parent_id
    ''', parentIds);
    return {
      for (final row in rows)
        row['parent_id'] as int: row['max_created'] as int,
    };
  }

  /// Returns {parentId: [childName, ...]} for the given parent IDs.
  Future<Map<int, List<String>>> getChildNamesForParents(List<int> parentIds) async {
    if (parentIds.isEmpty) return {};
    final db = await database;
    final placeholders = parentIds.map((_) => '?').join(',');
    final rows = await db.rawQuery('''
      SELECT tr.parent_id, t.name
      FROM task_relationships tr
      INNER JOIN tasks t ON tr.child_id = t.id
      WHERE tr.parent_id IN ($placeholders)
      AND t.completed_at IS NULL AND t.skipped_at IS NULL
    ''', parentIds);
    final result = <int, List<String>>{};
    for (final row in rows) {
      final parentId = row['parent_id'] as int;
      result.putIfAbsent(parentId, () => []).add(row['name'] as String);
    }
    return result;
  }

  /// Returns true if a task has at least one child in task_relationships.
  Future<bool> hasChildren(int taskId) async {
    final db = await database;
    final result = await db.rawQuery(
      'SELECT 1 FROM task_relationships WHERE parent_id = ? LIMIT 1',
      [taskId],
    );
    return result.isNotEmpty;
  }

  /// Returns true if [toId] is reachable from [fromId] via parent→child edges.
  Future<bool> hasPath(int fromId, int toId) async {
    final db = await database;
    final result = await db.rawQuery('''
      WITH RECURSIVE descendants(id) AS (
        SELECT child_id FROM task_relationships WHERE parent_id = ?
        UNION
        SELECT tr.child_id FROM task_relationships tr
        INNER JOIN descendants d ON tr.parent_id = d.id
      )
      SELECT 1 FROM descendants WHERE id = ? LIMIT 1
    ''', [fromId, toId]);
    return result.isNotEmpty;
  }

  Future<List<int>> getParentIds(int childId) async {
    final db = await database;
    final maps = await db.query(
      'task_relationships',
      columns: ['parent_id'],
      where: 'child_id = ?',
      whereArgs: [childId],
    );
    return maps.map((m) => m['parent_id'] as int).toList();
  }

  Future<List<int>> getChildIds(int parentId) async {
    final db = await database;
    final maps = await db.query(
      'task_relationships',
      columns: ['child_id'],
      where: 'parent_id = ?',
      whereArgs: [parentId],
    );
    return maps.map((m) => m['child_id'] as int).toList();
  }

  /// Returns all child IDs for multiple parent IDs in a single query.
  Future<Set<int>> getChildIdsForParents(List<int> parentIds) async {
    if (parentIds.isEmpty) return {};
    final db = await database;
    final placeholders = List.filled(parentIds.length, '?').join(',');
    final maps = await db.query(
      'task_relationships',
      columns: ['child_id'],
      where: 'parent_id IN ($placeholders)',
      whereArgs: parentIds,
    );
    return maps.map((m) => m['child_id'] as int).toSet();
  }

  Future<void> updateTaskName(int taskId, String name) async {
    final db = await database;
    await db.update('tasks', {'name': name, ..._dirtyFields()}, where: 'id = ?', whereArgs: [taskId]);
  }

  Future<void> updateTaskUrl(int taskId, String? url) async {
    final db = await database;
    await db.update('tasks', {'url': url, ..._dirtyFields()}, where: 'id = ?', whereArgs: [taskId]);
  }

  Future<void> updateTaskPriority(int taskId, int priority) async {
    final db = await database;
    await db.update('tasks', {'priority': priority, ..._dirtyFields()}, where: 'id = ?', whereArgs: [taskId]);
  }

  Future<void> updateTaskSomeday(int taskId, bool isSomeday) async {
    final db = await database;
    await db.update('tasks', {'is_someday': isSomeday ? 1 : 0, ..._dirtyFields()}, where: 'id = ?', whereArgs: [taskId]);
  }

  Future<void> updateTaskDeadline(int taskId, String? deadline, {String deadlineType = 'due_by'}) async {
    final db = await database;
    await db.update('tasks', {'deadline': deadline, 'deadline_type': deadlineType, ..._dirtyFields()}, where: 'id = ?', whereArgs: [taskId]);
    // If the task is now due today, clear any Today's 5 removal tombstone so it
    // can auto-pin. Bug fix (PR #72 review finding #2): once every unpin writes
    // a tombstone, a task unpinned earlier today would stay suppressed and NOT
    // auto-pin when later given a today deadline. "Due today" is a deliberate
    // prioritization that overrides an earlier same-day unpin.
    final now = DateTime.now();
    final today =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
    if (deadline == today) {
      await unsuppressDeadlineAutoPin(today, taskId);
    }
  }

  /// Returns leaf task IDs that should be auto-pinned due to deadlines.
  /// Only includes tasks whose deadline is exactly today (not overdue).
  /// Overdue tasks rely on weight boost (ramp-down) instead of auto-pin.
  ///
  /// Bug fix: Previously used `deadline <= today` which auto-pinned all
  /// overdue tasks too. Now uses `deadline = today` so only today's
  /// deadlines get force-pinned. Overdue tasks still get weight boost.
  Future<Set<int>> getDeadlinePinLeafIds({DateTime? now}) async {
    final db = await database;
    final date = now ?? DateTime.now();
    final today = '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
    final rows = await db.rawQuery('''
      WITH
        deadline_due(task_id) AS (
          SELECT id FROM tasks
          WHERE deadline IS NOT NULL AND deadline = ?
          AND completed_at IS NULL AND skipped_at IS NULL
        ),
        all_descendants(id) AS (
          SELECT task_id FROM deadline_due
          UNION
          SELECT tr.child_id FROM task_relationships tr
          INNER JOIN all_descendants d ON tr.parent_id = d.id
          INNER JOIN tasks c ON tr.child_id = c.id
          WHERE c.completed_at IS NULL AND c.skipped_at IS NULL
        )
      SELECT DISTINCT d.id FROM all_descendants d
      INNER JOIN tasks t ON d.id = t.id
      WHERE t.completed_at IS NULL
      AND t.skipped_at IS NULL
      AND t.id NOT IN (
        SELECT DISTINCT tr2.parent_id FROM task_relationships tr2
        INNER JOIN tasks c ON tr2.child_id = c.id
        WHERE c.completed_at IS NULL AND c.skipped_at IS NULL
      )
    ''', [today]);
    return rows.map((r) => r['id'] as int).toSet();
  }

  /// Cheap existence check: is any (not done/skipped) task due exactly today?
  /// Used to gate the heavier deadline-pin reconcile (`getDeadlinePinLeafIds`'s
  /// recursive descendant walk + the suppression lookup) on the refresh hot
  /// path — on a day with nothing due today this short-circuits both away.
  Future<bool> hasDeadlineDueToday({DateTime? now}) async {
    final db = await database;
    final date = now ?? DateTime.now();
    final today = '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
    final rows = await db.rawQuery(
      'SELECT 1 FROM tasks WHERE deadline = ? '
      'AND completed_at IS NULL AND skipped_at IS NULL LIMIT 1',
      [today]);
    return rows.isNotEmpty;
  }

  /// Returns the nearest ancestor's deadline info for a task, or null if none.
  /// Walks up the ancestor chain and returns the closest deadline found.
  Future<({String deadline, String deadlineType, String sourceName})?> getInheritedDeadline(int taskId) async {
    final db = await database;
    final rows = await db.rawQuery('''
      WITH RECURSIVE ancestors(id, depth) AS (
        SELECT parent_id, 1 FROM task_relationships WHERE child_id = ?
        UNION ALL
        SELECT tr.parent_id, a.depth + 1
        FROM task_relationships tr
        INNER JOIN ancestors a ON tr.child_id = a.id
      )
      SELECT t.name, t.deadline, t.deadline_type FROM tasks t
      INNER JOIN ancestors a ON t.id = a.id
      WHERE t.deadline IS NOT NULL
      ORDER BY a.depth ASC
      LIMIT 1
    ''', [taskId]);
    if (rows.isEmpty) return null;
    final row = rows.first;
    return (
      deadline: row['deadline'] as String,
      deadlineType: row['deadline_type'] as String? ?? 'due_by',
      sourceName: row['name'] as String,
    );
  }

  /// Returns effective deadline info for a batch of task IDs.
  /// For each task, returns the nearest deadline (own or inherited from ancestor).
  /// Result maps task ID -> deadline string.
  Future<Map<int, ({String deadline, String type})>> getEffectiveDeadlines(List<int> taskIds) async {
    if (taskIds.isEmpty) return {};
    final db = await database;
    final result = <int, ({String deadline, String type})>{};

    // First, add tasks that have their own deadline
    for (var i = 0; i < taskIds.length; i += 500) {
      final batch = taskIds.sublist(i, i + 500 > taskIds.length ? taskIds.length : i + 500);
      final placeholders = batch.map((_) => '?').join(',');
      final rows = await db.rawQuery(
        'SELECT id, deadline, deadline_type FROM tasks WHERE id IN ($placeholders) AND deadline IS NOT NULL',
        batch,
      );
      for (final row in rows) {
        result[row['id'] as int] = (
          deadline: row['deadline'] as String,
          type: row['deadline_type'] as String? ?? 'due_by',
        );
      }
    }

    // For tasks without own deadline, inherit the nearest ancestor's deadline.
    // CR-fix I-52: this was a per-task loop, each iteration running a full
    // recursive ancestor CTE — an N+1 on the refresh hot path
    // (_loadAuxiliaryData runs on every mutation). A root with 50 undeadlined
    // children fired 50 recursive walks per tap. Now one batched recursive CTE
    // per 500-id chunk, keyed by target_id (same shape as
    // getEffectiveScheduledTodayIds). Rows come back nearest-ancestor-first per
    // target; we keep the first hit for each, matching the old ORDER BY depth
    // ASC LIMIT 1 semantics.
    final remaining = taskIds.where((id) => !result.containsKey(id)).toList();
    for (var i = 0; i < remaining.length; i += 500) {
      final batch = remaining.sublist(i, i + 500 > remaining.length ? remaining.length : i + 500);
      final placeholders = batch.map((_) => '?').join(',');
      final rows = await db.rawQuery('''
        WITH RECURSIVE target_ancestors(target_id, ancestor_id, depth) AS (
          SELECT tr.child_id, tr.parent_id, 1
          FROM task_relationships tr
          WHERE tr.child_id IN ($placeholders)
          UNION ALL
          SELECT ta.target_id, tr.parent_id, ta.depth + 1
          FROM target_ancestors ta
          INNER JOIN task_relationships tr ON tr.child_id = ta.ancestor_id
        )
        SELECT ta.target_id AS target_id, t.deadline AS deadline,
               t.deadline_type AS deadline_type
        FROM target_ancestors ta
        INNER JOIN tasks t ON t.id = ta.ancestor_id
        WHERE t.deadline IS NOT NULL
        ORDER BY ta.target_id ASC, ta.depth ASC
      ''', batch);
      for (final row in rows) {
        final targetId = row['target_id'] as int;
        // Nearest-first ordering → the first row per target is the shallowest.
        if (result.containsKey(targetId)) continue;
        result[targetId] = (
          deadline: row['deadline'] as String,
          type: row['deadline_type'] as String? ?? 'due_by',
        );
      }
    }
    return result;
  }

  /// Returns a map of leaf task ID -> days until the nearest deadline
  /// (from self or any ancestor). Used for weight boosting.
  /// Only includes leaves within the 14-day window (or overdue up to 14 days).
  ///
  /// Bug fix: Previously excluded 'on' deadlines entirely. Now includes them
  /// on the day itself and when overdue. Before: 'on' tasks got no weight
  /// boost ever, making them unlikely to appear in Today's 5 when due.
  /// After: 'on' tasks get the same boost as 'due_by' on day 0 and overdue.
  Future<Map<int, int>> getDeadlineBoostedLeafData({DateTime? now}) async {
    final db = await database;
    final date = now ?? DateTime.now();
    final today = DateTime(date.year, date.month, date.day);
    // Fetch all tasks with deadlines (active only).
    // 'due_by' deadlines get weight boost within 14-day window (ramp-up).
    // 'on' deadlines get weight boost only on the day itself or when overdue
    // (silent until the date, then boosted so they appear in Today's 5).
    final deadlineTasks = await db.rawQuery('''
      SELECT id, deadline, deadline_type FROM tasks
      WHERE deadline IS NOT NULL
      AND completed_at IS NULL AND skipped_at IS NULL
    ''');
    if (deadlineTasks.isEmpty) return {};

    // For each deadline task, compute days until and find leaf descendants
    final leafDaysMap = <int, int>{};

    for (final row in deadlineTasks) {
      final taskId = row['id'] as int;
      final deadlineStr = row['deadline'] as String;
      final deadlineType = row['deadline_type'] as String? ?? 'due_by';
      final deadlineDate = DateTime.tryParse(deadlineStr);
      if (deadlineDate == null) continue;
      final daysUntil = DateTime(deadlineDate.year, deadlineDate.month, deadlineDate.day)
          .difference(today).inDays;
      // Only boost within 14-day window (approaching or overdue)
      if (daysUntil.abs() > 14) continue;
      // 'on' deadlines: only boost on the day itself or when overdue
      if (deadlineType == 'on' && daysUntil > 0) continue;

      // Get leaf descendants (includes self if it's a leaf)
      final leafRows = await db.rawQuery('''
        WITH RECURSIVE descendants(id) AS (
          SELECT ?
          UNION
          SELECT tr.child_id FROM task_relationships tr
          INNER JOIN descendants d ON tr.parent_id = d.id
          INNER JOIN tasks c ON tr.child_id = c.id
          WHERE c.completed_at IS NULL AND c.skipped_at IS NULL
        )
        SELECT d.id FROM descendants d
        INNER JOIN tasks t ON d.id = t.id
        WHERE t.completed_at IS NULL AND t.skipped_at IS NULL
        AND t.id NOT IN (
          SELECT DISTINCT tr2.parent_id FROM task_relationships tr2
          INNER JOIN tasks c ON tr2.child_id = c.id
          WHERE c.completed_at IS NULL AND c.skipped_at IS NULL
        )
      ''', [taskId]);

      for (final leafRow in leafRows) {
        final leafId = leafRow['id'] as int;
        // Keep the closest (smallest abs) deadline
        final existing = leafDaysMap[leafId];
        if (existing == null || daysUntil.abs() < existing.abs()) {
          leafDaysMap[leafId] = daysUntil;
        }
      }
    }
    return leafDaysMap;
  }

  Future<void> updateTaskStarred(int taskId, bool isStarred, {int? starOrder}) async {
    final db = await database;
    final fields = <String, dynamic>{
      'is_starred': isStarred ? 1 : 0,
      'star_order': starOrder,
      ..._dirtyFields(),
    };
    await db.update('tasks', fields, where: 'id = ?', whereArgs: [taskId]);
  }

  Future<List<Task>> getStarredTasks() async {
    final db = await database;
    final maps = await db.query(
      'tasks',
      where: 'is_starred = 1 AND completed_at IS NULL AND skipped_at IS NULL',
      orderBy: 'star_order ASC',
    );
    return maps.map((m) => Task.fromMap(m)).toList();
  }

  Future<int> getMaxStarOrder() async {
    final db = await database;
    final result = await db.rawQuery('SELECT MAX(star_order) as max_order FROM tasks WHERE is_starred = 1');
    return (result.first['max_order'] as int?) ?? -1;
  }

  /// Batch-updates star_order for all given task IDs in a single transaction.
  Future<void> reorderStarredTasks(List<int> taskIds) async {
    final db = await database;
    await db.transaction((txn) async {
      for (int i = 0; i < taskIds.length; i++) {
        await txn.update('tasks', {'star_order': i, ..._dirtyFields()},
            where: 'id = ?', whereArgs: [taskIds[i]]);
      }
    });
  }

  Future<void> markWorkedOn(int taskId) async {
    final db = await database;
    await db.update(
      'tasks',
      {'last_worked_at': DateTime.now().millisecondsSinceEpoch, ..._dirtyFields()},
      where: 'id = ?',
      whereArgs: [taskId],
    );
  }

  Future<void> unmarkWorkedOn(int taskId, {int? restoreTo}) async {
    final db = await database;
    await db.update(
      'tasks',
      {'last_worked_at': restoreTo, ..._dirtyFields()},
      where: 'id = ?',
      whereArgs: [taskId],
    );
  }


  Future<void> removeRelationship(int parentId, int childId) async {
    final db = await database;
    await db.transaction((txn) async {
      final rows = await txn.rawQuery(
        'SELECT id, sync_id FROM tasks WHERE id IN (?, ?)', [parentId, childId]);
      final syncIds = <int, String>{};
      for (final r in rows) {
        final sid = r['sync_id'] as String?;
        if (sid != null) syncIds[r['id'] as int] = sid;
      }
      await txn.delete(
        'task_relationships',
        where: 'parent_id = ? AND child_id = ?',
        whereArgs: [parentId, childId],
      );
      if (syncIds.containsKey(parentId) && syncIds.containsKey(childId)) {
        await txn.insert('sync_queue', {
          'entity_type': 'relationship',
          'action': 'remove',
          'key1': syncIds[parentId],
          'key2': syncIds[childId],
          'created_at': DateTime.now().millisecondsSinceEpoch,
        });
      }
    });
  }

  /// Returns the names of tasks that depend on [taskId] (i.e. tasks that
  /// will be freed when [taskId] is completed). Only returns uncompleted,
  /// unskipped dependents — already-resolved ones are excluded.
  Future<List<String>> getDependentTaskNames(int taskId) async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT t.name
      FROM task_dependencies td
      INNER JOIN tasks t ON td.task_id = t.id
      WHERE td.depends_on_id = ?
        AND t.completed_at IS NULL
        AND t.skipped_at IS NULL
    ''', [taskId]);
    return rows.map((r) => r['name'] as String).toList();
  }

  /// Marks a task as completed by setting completed_at to now.
  /// Also removes dependency links where this task was a blocker, since
  /// a completed task no longer blocks anything. Returns the removed
  /// dependency rows for undo support.
  Future<List<({int taskId, int dependsOnId})>> completeTask(int taskId) async {
    final db = await database;
    return db.transaction((txn) async {
      // Capture dependencies that will be removed (for undo support).
      final depRows = await txn.query(
        'task_dependencies',
        where: 'depends_on_id = ?',
        whereArgs: [taskId],
      );
      final removedDeps = depRows
          .map((r) => (taskId: r['task_id'] as int, dependsOnId: r['depends_on_id'] as int))
          .toList();

      await txn.update(
        'tasks',
        {'completed_at': DateTime.now().millisecondsSinceEpoch, ..._dirtyFields()},
        where: 'id = ?',
        whereArgs: [taskId],
      );
      // Remove dependency links — completed task no longer blocks dependents.
      // Bug fix: also enqueue sync_queue entries so removals propagate to Firestore.
      // Before fix: deps were deleted locally but never synced, causing remote to
      // reintroduce them on next pull.
      if (removedDeps.isNotEmpty) {
        await txn.delete(
          'task_dependencies',
          where: 'depends_on_id = ?',
          whereArgs: [taskId],
        );
        await _enqueueDependencySyncEntries(txn, removedDeps, 'remove');
      }
      return removedDeps;
    });
  }

  /// Marks a task as skipped by setting skipped_at to now.
  /// Also removes dependency links where this task was a blocker (same as
  /// completeTask). Returns removed deps for undo support.
  Future<List<({int taskId, int dependsOnId})>> skipTask(int taskId) async {
    final db = await database;
    return db.transaction((txn) async {
      final depRows = await txn.query(
        'task_dependencies',
        where: 'depends_on_id = ?',
        whereArgs: [taskId],
      );
      final removedDeps = depRows
          .map((r) => (taskId: r['task_id'] as int, dependsOnId: r['depends_on_id'] as int))
          .toList();

      await txn.update(
        'tasks',
        {'skipped_at': DateTime.now().millisecondsSinceEpoch, ..._dirtyFields()},
        where: 'id = ?',
        whereArgs: [taskId],
      );
      // Remove dependency links — skipped task no longer blocks dependents.
      // Bug fix: enqueue sync_queue entries so removals propagate to Firestore.
      if (removedDeps.isNotEmpty) {
        await txn.delete(
          'task_dependencies',
          where: 'depends_on_id = ?',
          whereArgs: [taskId],
        );
        await _enqueueDependencySyncEntries(txn, removedDeps, 'remove');
      }
      return removedDeps;
    });
  }

  /// Un-skips a task by clearing skipped_at.
  /// Optionally restores dependency links that were removed on skip.
  Future<void> unskipTask(int taskId, {
    List<({int taskId, int dependsOnId})> restoredDeps = const [],
  }) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.update(
        'tasks',
        {'skipped_at': null, ..._dirtyFields()},
        where: 'id = ?',
        whereArgs: [taskId],
      );
      // Bug fix: enqueue sync_queue 'add' entries so restored deps propagate to
      // Firestore. Before fix: restored deps stayed local-only.
      for (final dep in restoredDeps) {
        await txn.insert('task_dependencies', {
          'task_id': dep.taskId,
          'depends_on_id': dep.dependsOnId,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      if (restoredDeps.isNotEmpty) {
        await _enqueueDependencySyncEntries(txn, restoredDeps, 'add');
      }
    });
  }

  /// Un-completes a task by clearing completed_at.
  /// Optionally restores dependency links that were removed on completion.
  Future<void> uncompleteTask(int taskId, {
    List<({int taskId, int dependsOnId})> restoredDeps = const [],
  }) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.update(
        'tasks',
        {'completed_at': null, ..._dirtyFields()},
        where: 'id = ?',
        whereArgs: [taskId],
      );
      // Restore dependency links that were removed when the task was completed.
      // Bug fix: enqueue sync_queue 'add' entries so restored deps propagate to
      // Firestore. Before fix: restored deps stayed local-only.
      for (final dep in restoredDeps) {
        await txn.insert(
          'task_dependencies',
          {'task_id': dep.taskId, 'depends_on_id': dep.dependsOnId},
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
      if (restoredDeps.isNotEmpty) {
        await _enqueueDependencySyncEntries(txn, restoredDeps, 'add');
      }
    });
  }

  /// Deletes a task and returns its relationships and schedules for undo support.
  // PERFORMANCE: transaction batches reads + deletes into a single DB round-trip
  Future<({
    List<int> parentIds,
    List<int> childIds,
    List<int> dependsOnIds,
    List<int> dependedByIds,
    List<TaskSchedule> schedules,
  })> deleteTaskWithRelationships(int taskId) async {
    final db = await database;
    return db.transaction((txn) async {
      // Capture sync_id before deletion for sync queue
      final taskRow = await txn.query('tasks', columns: ['sync_id'], where: 'id = ?', whereArgs: [taskId]);
      final syncId = taskRow.firstOrNull?['sync_id'] as String?;

      final parentMaps = await txn.query(
        'task_relationships',
        columns: ['parent_id'],
        where: 'child_id = ?',
        whereArgs: [taskId],
      );
      final childMaps = await txn.query(
        'task_relationships',
        columns: ['child_id'],
        where: 'parent_id = ?',
        whereArgs: [taskId],
      );
      final dependsOnMaps = await txn.query(
        'task_dependencies',
        columns: ['depends_on_id'],
        where: 'task_id = ?',
        whereArgs: [taskId],
      );
      final dependedByMaps = await txn.query(
        'task_dependencies',
        columns: ['task_id'],
        where: 'depends_on_id = ?',
        whereArgs: [taskId],
      );

      // Capture schedules before CASCADE delete wipes them
      final scheduleMaps = await txn.query('task_schedules',
        where: 'task_id = ?', whereArgs: [taskId]);
      final schedules = scheduleMaps.map((m) => TaskSchedule.fromMap(m)).toList();

      // Bug fix: enqueue relationship/dependency removal sync events before
      // deleting. Before fix: only task deletion was synced, leaving orphan
      // relationship/dependency docs in Firestore on other devices.
      final now = DateTime.now().millisecondsSinceEpoch;
      final relSyncRows = await txn.rawQuery('''
        SELECT p.sync_id AS parent_sync_id, c.sync_id AS child_sync_id
        FROM task_relationships tr
        JOIN tasks p ON p.id = tr.parent_id
        JOIN tasks c ON c.id = tr.child_id
        WHERE tr.parent_id = ? OR tr.child_id = ?
      ''', [taskId, taskId]);
      for (final row in relSyncRows) {
        final pSyncId = row['parent_sync_id'] as String?;
        final cSyncId = row['child_sync_id'] as String?;
        if (pSyncId != null && cSyncId != null) {
          await txn.insert('sync_queue', {
            'entity_type': 'relationship',
            'action': 'remove',
            'key1': pSyncId,
            'key2': cSyncId,
            'created_at': now,
          });
        }
      }
      final depSyncRows = await txn.rawQuery('''
        SELECT t.sync_id AS task_sync_id, d.sync_id AS depends_on_sync_id
        FROM task_dependencies td
        JOIN tasks t ON t.id = td.task_id
        JOIN tasks d ON d.id = td.depends_on_id
        WHERE td.task_id = ? OR td.depends_on_id = ?
      ''', [taskId, taskId]);
      for (final row in depSyncRows) {
        final tSyncId = row['task_sync_id'] as String?;
        final dSyncId = row['depends_on_sync_id'] as String?;
        if (tSyncId != null && dSyncId != null) {
          await txn.insert('sync_queue', {
            'entity_type': 'dependency',
            'action': 'remove',
            'key1': tSyncId,
            'key2': dSyncId,
            'created_at': now,
          });
        }
      }
      // Enqueue schedule removal sync events
      for (final schedule in schedules) {
        if (schedule.syncId != null) {
          await txn.insert('sync_queue', {
            'entity_type': 'schedule',
            'action': 'remove',
            'key1': schedule.syncId!,
            'key2': '',
            'created_at': now,
          });
        }
      }

      await txn.delete('task_relationships',
          where: 'parent_id = ? OR child_id = ?',
          whereArgs: [taskId, taskId]);
      await txn.delete('task_dependencies',
          where: 'task_id = ? OR depends_on_id = ?',
          whereArgs: [taskId, taskId]);
      await txn.delete('tasks', where: 'id = ?', whereArgs: [taskId]);

      // Enqueue task deletion for sync
      if (syncId != null) {
        await txn.insert('sync_queue', {
          'entity_type': 'task',
          'action': 'remove',
          'key1': syncId,
          'key2': '',
          'created_at': now,
        });
      }

      return (
        parentIds: parentMaps.map((m) => m['parent_id'] as int).toList(),
        childIds: childMaps.map((m) => m['child_id'] as int).toList(),
        dependsOnIds: dependsOnMaps.map((m) => m['depends_on_id'] as int).toList(),
        dependedByIds: dependedByMaps.map((m) => m['task_id'] as int).toList(),
        schedules: schedules,
      );
    });
  }

  /// Restores a previously deleted task with its original ID and relationships.
  /// If [removeReparentLinks] is provided, those reparent links are removed
  /// (used to undo the reparenting that happened during delete-and-reparent).
  // PERFORMANCE: transaction batches task insert + N relationship inserts
  Future<void> restoreTask(
    Task task,
    List<int> parentIds,
    List<int> childIds, {
    List<int> dependsOnIds = const [],
    List<int> dependedByIds = const [],
    List<({int parentId, int childId})> removeReparentLinks = const [],
    List<TaskSchedule> schedules = const [],
  }) async {
    final db = await database;
    await db.transaction((txn) async {
      // Remove reparent links that were added during deletion
      for (final link in removeReparentLinks) {
        await txn.delete('task_relationships',
            where: 'parent_id = ? AND child_id = ?',
            whereArgs: [link.parentId, link.childId]);
      }

      // Cancel pending sync deletion entries for this task
      if (task.syncId != null) {
        await txn.delete('sync_queue',
          where: "entity_type = 'task' AND action = 'remove' AND key1 = ?",
          whereArgs: [task.syncId]);
      }

      // Re-insert task as 'pending' so it gets re-pushed to cloud
      final map = task.toMap();
      map['sync_status'] = 'pending';
      await txn.insert('tasks', map);
      await _relinkXpEventsInTxn(txn, [task]);

      for (final parentId in parentIds) {
        await txn.insert('task_relationships', {
          'parent_id': parentId,
          'child_id': task.id!,
        });
      }
      for (final childId in childIds) {
        await txn.insert('task_relationships', {
          'parent_id': task.id!,
          'child_id': childId,
        });
      }
      for (final depId in dependsOnIds) {
        await txn.insert('task_dependencies', {
          'task_id': task.id!,
          'depends_on_id': depId,
        });
      }
      for (final depById in dependedByIds) {
        await txn.insert('task_dependencies', {
          'task_id': depById,
          'depends_on_id': task.id!,
        });
      }

      // Cancel pending sync removal entries for restored relationships
      if (task.syncId != null) {
        // Look up sync_ids for related tasks
        final allRelatedIds = <int>{...parentIds, ...childIds, ...dependsOnIds, ...dependedByIds};
        if (allRelatedIds.isNotEmpty) {
          final placeholders = allRelatedIds.map((_) => '?').join(',');
          final syncRows = await txn.rawQuery(
            'SELECT id, sync_id FROM tasks WHERE id IN ($placeholders) AND sync_id IS NOT NULL',
            allRelatedIds.toList());
          final syncMap = <int, String>{};
          for (final r in syncRows) {
            syncMap[r['id'] as int] = r['sync_id'] as String;
          }

          // Cancel relationship removal entries and enqueue additions
          final now = DateTime.now().millisecondsSinceEpoch;
          for (final pid in parentIds) {
            final pSyncId = syncMap[pid];
            if (pSyncId != null) {
              await txn.delete('sync_queue',
                where: "entity_type = 'relationship' AND action = 'remove' AND key1 = ? AND key2 = ?",
                whereArgs: [pSyncId, task.syncId]);
              await txn.insert('sync_queue', {
                'entity_type': 'relationship', 'action': 'add',
                'key1': pSyncId, 'key2': task.syncId!, 'created_at': now,
              });
            }
          }
          for (final cid in childIds) {
            final cSyncId = syncMap[cid];
            if (cSyncId != null) {
              await txn.delete('sync_queue',
                where: "entity_type = 'relationship' AND action = 'remove' AND key1 = ? AND key2 = ?",
                whereArgs: [task.syncId, cSyncId]);
              await txn.insert('sync_queue', {
                'entity_type': 'relationship', 'action': 'add',
                'key1': task.syncId!, 'key2': cSyncId, 'created_at': now,
              });
            }
          }
          for (final depId in dependsOnIds) {
            final dSyncId = syncMap[depId];
            if (dSyncId != null) {
              await txn.delete('sync_queue',
                where: "entity_type = 'dependency' AND action = 'remove' AND key1 = ? AND key2 = ?",
                whereArgs: [task.syncId, dSyncId]);
              await txn.insert('sync_queue', {
                'entity_type': 'dependency', 'action': 'add',
                'key1': task.syncId!, 'key2': dSyncId, 'created_at': now,
              });
            }
          }
          for (final depById in dependedByIds) {
            final dbSyncId = syncMap[depById];
            if (dbSyncId != null) {
              await txn.delete('sync_queue',
                where: "entity_type = 'dependency' AND action = 'remove' AND key1 = ? AND key2 = ?",
                whereArgs: [dbSyncId, task.syncId]);
              await txn.insert('sync_queue', {
                'entity_type': 'dependency', 'action': 'add',
                'key1': dbSyncId, 'key2': task.syncId!, 'created_at': now,
              });
            }
          }
        }
      }

      // Restore schedules that were captured before CASCADE delete
      if (schedules.isNotEmpty) {
        await _restoreSchedulesInTxn(txn, schedules, task.syncId);
      }
    });
  }

  /// Shared helper: re-inserts schedules and manages sync queue entries.
  /// [taskSyncId] is the sync_id of the owning task (needed for sync queue key2).
  Future<void> _restoreSchedulesInTxn(
    Transaction txn,
    List<TaskSchedule> schedules,
    String? taskSyncId,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final s in schedules) {
      await txn.insert('task_schedules', s.toMap());
      if (s.syncId != null) {
        // Cancel any pending sync removal for this schedule
        await txn.delete('sync_queue',
          where: "entity_type = 'schedule' AND action = 'remove' AND key1 = ?",
          whereArgs: [s.syncId]);
        // Enqueue sync addition
        if (taskSyncId != null) {
          await txn.insert('sync_queue', {
            'entity_type': 'schedule', 'action': 'add',
            'key1': s.syncId!, 'key2': taskSyncId, 'created_at': now,
          });
        }
      }
    }
  }

  /// Marks a task as started by setting started_at to now.
  Future<void> startTask(int taskId) async {
    final db = await database;
    await db.update(
      'tasks',
      {'started_at': DateTime.now().millisecondsSinceEpoch, ..._dirtyFields()},
      where: 'id = ?',
      whereArgs: [taskId],
    );
  }

  /// Un-starts a task by clearing started_at.
  Future<void> unstartTask(int taskId) async {
    final db = await database;
    await db.update(
      'tasks',
      {'started_at': null, ..._dirtyFields()},
      where: 'id = ?',
      whereArgs: [taskId],
    );
  }

  // --- Task dependency methods ---

  Future<void> addDependency(int taskId, int dependsOnId) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.insert('task_dependencies', {
        'task_id': taskId,
        'depends_on_id': dependsOnId,
      });
      final rows = await txn.rawQuery(
        'SELECT id, sync_id FROM tasks WHERE id IN (?, ?)', [taskId, dependsOnId]);
      final syncIds = <int, String>{};
      for (final r in rows) {
        final sid = r['sync_id'] as String?;
        if (sid != null) syncIds[r['id'] as int] = sid;
      }
      if (syncIds.containsKey(taskId) && syncIds.containsKey(dependsOnId)) {
        await txn.insert('sync_queue', {
          'entity_type': 'dependency',
          'action': 'add',
          'key1': syncIds[taskId],
          'key2': syncIds[dependsOnId],
          'created_at': DateTime.now().millisecondsSinceEpoch,
        });
      }
    });
  }

  Future<void> removeDependency(int taskId, int dependsOnId) async {
    final db = await database;
    await db.transaction((txn) async {
      final rows = await txn.rawQuery(
        'SELECT id, sync_id FROM tasks WHERE id IN (?, ?)', [taskId, dependsOnId]);
      final syncIds = <int, String>{};
      for (final r in rows) {
        final sid = r['sync_id'] as String?;
        if (sid != null) syncIds[r['id'] as int] = sid;
      }
      await txn.delete(
        'task_dependencies',
        where: 'task_id = ? AND depends_on_id = ?',
        whereArgs: [taskId, dependsOnId],
      );
      if (syncIds.containsKey(taskId) && syncIds.containsKey(dependsOnId)) {
        await txn.insert('sync_queue', {
          'entity_type': 'dependency',
          'action': 'remove',
          'key1': syncIds[taskId],
          'key2': syncIds[dependsOnId],
          'created_at': DateTime.now().millisecondsSinceEpoch,
        });
      }
    });
  }

  /// Returns all tasks that [taskId] depends on (completed or not, for UI).
  Future<List<Task>> getDependencies(int taskId) async {
    final db = await database;
    final maps = await db.rawQuery('''
      SELECT t.* FROM tasks t
      INNER JOIN task_dependencies td ON t.id = td.depends_on_id
      WHERE td.task_id = ?
      ORDER BY t.name ASC
    ''', [taskId]);
    return _tasksFromMaps(maps);
  }

  /// Returns the subset of [taskIds] that have at least one unresolved
  /// (non-completed, non-skipped, not worked-on-today) dependency.
  Future<Set<int>> getBlockedTaskIds(List<int> taskIds) async {
    if (taskIds.isEmpty) return {};
    final db = await database;
    final now = DateTime.now();
    final startOfTodayMs =
        DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
    final placeholders = taskIds.map((_) => '?').join(',');
    final rows = await db.rawQuery('''
      SELECT DISTINCT td.task_id
      FROM task_dependencies td
      INNER JOIN tasks t ON td.depends_on_id = t.id
      WHERE td.task_id IN ($placeholders)
        AND t.completed_at IS NULL
        AND t.skipped_at IS NULL
        AND NOT (t.last_worked_at IS NOT NULL
                 AND t.last_worked_at >= ?)
    ''', [...taskIds, startOfTodayMs]);
    return rows.map((r) => r['task_id'] as int).toSet();
  }

  /// Returns a map of blocked task ID → dependency task name for display.
  /// Only includes tasks with unresolved (non-completed, non-skipped,
  /// not worked-on-today) dependencies.
  Future<Map<int, ({int blockerId, String blockerName})>> getBlockedTaskInfo(List<int> taskIds) async {
    if (taskIds.isEmpty) return {};
    final db = await database;
    final now = DateTime.now();
    final startOfTodayMs =
        DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
    final placeholders = taskIds.map((_) => '?').join(',');
    final rows = await db.rawQuery('''
      SELECT td.task_id, td.depends_on_id, t.name
      FROM task_dependencies td
      INNER JOIN tasks t ON td.depends_on_id = t.id
      WHERE td.task_id IN ($placeholders)
        AND t.completed_at IS NULL
        AND t.skipped_at IS NULL
        AND NOT (t.last_worked_at IS NOT NULL
                 AND t.last_worked_at >= ?)
    ''', [...taskIds, startOfTodayMs]);
    final result = <int, ({int blockerId, String blockerName})>{};
    for (final row in rows) {
      result[row['task_id'] as int] = (
        blockerId: row['depends_on_id'] as int,
        blockerName: row['name'] as String,
      );
    }
    return result;
  }

  /// Returns all dependency pairs where both task_id and depends_on_id are in
  /// [taskIds]. Unlike [getBlockedTaskInfo], this ignores blocker status
  /// (completed, skipped, worked-on-today) so it can be used for stable
  /// positional ordering.
  Future<Map<int, int>> getSiblingDependencyPairs(List<int> taskIds) async {
    if (taskIds.isEmpty) return {};
    final db = await database;
    final placeholders = taskIds.map((_) => '?').join(',');
    final rows = await db.rawQuery('''
      SELECT task_id, depends_on_id
      FROM task_dependencies
      WHERE task_id IN ($placeholders)
        AND depends_on_id IN ($placeholders)
    ''', [...taskIds, ...taskIds]);
    return {
      for (final row in rows)
        row['task_id'] as int: row['depends_on_id'] as int,
    };
  }

  /// Removes all dependencies for a task (used before setting a new single dependency).
  /// Enqueues sync removal events for each deleted dependency.
  Future<void> removeAllDependencies(int taskId) async {
    final db = await database;
    await db.transaction((txn) async {
      // Look up existing dependencies and their sync_ids before deleting
      final rows = await txn.rawQuery('''
        SELECT t1.sync_id AS task_sync_id, t2.sync_id AS depends_on_sync_id
        FROM task_dependencies td
        JOIN tasks t1 ON td.task_id = t1.id
        JOIN tasks t2 ON td.depends_on_id = t2.id
        WHERE td.task_id = ? AND t1.sync_id IS NOT NULL AND t2.sync_id IS NOT NULL
      ''', [taskId]);
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final row in rows) {
        await txn.insert('sync_queue', {
          'entity_type': 'dependency',
          'action': 'remove',
          'key1': row['task_sync_id'] as String,
          'key2': row['depends_on_sync_id'] as String,
          'created_at': now,
        });
      }
      await txn.delete('task_dependencies', where: 'task_id = ?', whereArgs: [taskId]);
    });
  }

  /// Returns true if there is a dependency path from [fromId] to [toId].
  /// Used for cycle detection on the dependency graph.
  Future<bool> hasDependencyPath(int fromId, int toId) async {
    final db = await database;
    final result = await db.rawQuery('''
      WITH RECURSIVE dep_chain(id) AS (
        SELECT depends_on_id FROM task_dependencies WHERE task_id = ?
        UNION
        SELECT td.depends_on_id FROM task_dependencies td
        INNER JOIN dep_chain dc ON td.task_id = dc.id
      )
      SELECT 1 FROM dep_chain WHERE id = ? LIMIT 1
    ''', [fromId, toId]);
    return result.isNotEmpty;
  }

  /// Deletes a task and reparents its children to its parents.
  /// Returns info needed for undo, including which reparent links were added.
  Future<({
    Task task,
    List<int> parentIds,
    List<int> childIds,
    List<int> dependsOnIds,
    List<int> dependedByIds,
    List<({int parentId, int childId})> addedReparentLinks,
    List<TaskSchedule> schedules,
  })> deleteTaskAndReparentChildren(int taskId) async {
    final db = await database;
    // Load task data before deleting
    final taskMaps = await db.query('tasks', where: 'id = ?', whereArgs: [taskId]);
    if (taskMaps.isEmpty) throw StateError('Task $taskId not found');
    final task = Task.fromMap(taskMaps.first);

    return db.transaction((txn) async {
      final parentMaps = await txn.query('task_relationships',
          columns: ['parent_id'], where: 'child_id = ?', whereArgs: [taskId]);
      final childMaps = await txn.query('task_relationships',
          columns: ['child_id'], where: 'parent_id = ?', whereArgs: [taskId]);
      final dependsOnMaps = await txn.query('task_dependencies',
          columns: ['depends_on_id'], where: 'task_id = ?', whereArgs: [taskId]);
      final dependedByMaps = await txn.query('task_dependencies',
          columns: ['task_id'], where: 'depends_on_id = ?', whereArgs: [taskId]);

      final parentIds = parentMaps.map((m) => m['parent_id'] as int).toList();
      final childIds = childMaps.map((m) => m['child_id'] as int).toList();
      final dependsOnIds = dependsOnMaps.map((m) => m['depends_on_id'] as int).toList();
      final dependedByIds = dependedByMaps.map((m) => m['task_id'] as int).toList();

      // Reparent: connect each child to each parent. Track which links are new.
      // CR-fix M-32: each pair ran a SELECT and then an INSERT. An ignored
      // insert returns 0, the same check addRelationship uses, so one
      // statement per pair is enough.
      final addedLinks = <({int parentId, int childId})>[];
      for (final parentId in parentIds) {
        for (final childId in childIds) {
          final inserted = await txn.insert('task_relationships', {
            'parent_id': parentId,
            'child_id': childId,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
          if (inserted != 0) {
            addedLinks.add((parentId: parentId, childId: childId));
          }
        }
      }

      // Enqueue sync events
      final now = DateTime.now().millisecondsSinceEpoch;
      // Look up sync_ids for all involved tasks
      final allIds = <int>{taskId, ...parentIds, ...childIds, ...dependsOnIds, ...dependedByIds};
      final idPlaceholders = allIds.map((_) => '?').join(',');
      final syncRows = await txn.rawQuery(
        'SELECT id, sync_id FROM tasks WHERE id IN ($idPlaceholders) AND sync_id IS NOT NULL',
        allIds.toList());
      final syncMap = <int, String>{};
      for (final r in syncRows) {
        syncMap[r['id'] as int] = r['sync_id'] as String;
      }
      // Enqueue task deletion
      final taskSyncId = syncMap[taskId];
      if (taskSyncId != null) {
        await txn.insert('sync_queue', {
          'entity_type': 'task', 'action': 'remove',
          'key1': taskSyncId, 'key2': '', 'created_at': now,
        });
      }
      // Enqueue new reparent relationship additions
      for (final link in addedLinks) {
        final pSyncId = syncMap[link.parentId];
        final cSyncId = syncMap[link.childId];
        if (pSyncId != null && cSyncId != null) {
          await txn.insert('sync_queue', {
            'entity_type': 'relationship', 'action': 'add',
            'key1': pSyncId, 'key2': cSyncId, 'created_at': now,
          });
        }
      }
      // Enqueue removed relationships (task's own parent/child links)
      for (final pid in parentIds) {
        final pSyncId = syncMap[pid];
        if (pSyncId != null && taskSyncId != null) {
          await txn.insert('sync_queue', {
            'entity_type': 'relationship', 'action': 'remove',
            'key1': pSyncId, 'key2': taskSyncId, 'created_at': now,
          });
        }
      }
      for (final cid in childIds) {
        final cSyncId = syncMap[cid];
        if (taskSyncId != null && cSyncId != null) {
          await txn.insert('sync_queue', {
            'entity_type': 'relationship', 'action': 'remove',
            'key1': taskSyncId, 'key2': cSyncId, 'created_at': now,
          });
        }
      }

      // Capture schedules before CASCADE delete wipes them
      final scheduleMaps = await txn.query('task_schedules',
        where: 'task_id = ?', whereArgs: [taskId]);
      final schedules = scheduleMaps.map((m) => TaskSchedule.fromMap(m)).toList();

      // Delete the task and its relationships/dependencies
      await txn.delete('task_relationships',
          where: 'parent_id = ? OR child_id = ?', whereArgs: [taskId, taskId]);
      await txn.delete('task_dependencies',
          where: 'task_id = ? OR depends_on_id = ?', whereArgs: [taskId, taskId]);
      await txn.delete('tasks', where: 'id = ?', whereArgs: [taskId]);

      return (
        task: task,
        parentIds: parentIds,
        childIds: childIds,
        dependsOnIds: dependsOnIds,
        dependedByIds: dependedByIds,
        addedReparentLinks: addedLinks,
        schedules: schedules,
      );
    });
  }

  /// Deletes a task and all its descendants (the entire subtree).
  /// Returns all deleted data for undo support.
  Future<({
    List<Task> deletedTasks,
    List<({int parentId, int childId})> deletedRelationships,
    List<({int taskId, int dependsOnId})> deletedDependencies,
    List<TaskSchedule> deletedSchedules,
  })> deleteTaskSubtree(int taskId) async {
    final db = await database;
    return db.transaction((txn) async {
      // Find all descendant IDs via recursive CTE
      final descendantRows = await txn.rawQuery('''
        WITH RECURSIVE subtree(id) AS (
          VALUES(?)
          UNION
          SELECT tr.child_id FROM task_relationships tr
          INNER JOIN subtree s ON tr.parent_id = s.id
        )
        SELECT id FROM subtree
      ''', [taskId]);
      final subtreeIds = descendantRows.map((r) => r['id'] as int).toSet();

      // Load all Task objects in the subtree
      final placeholders = subtreeIds.map((_) => '?').join(',');
      final taskMaps = await txn.rawQuery(
        'SELECT * FROM tasks WHERE id IN ($placeholders)', subtreeIds.toList());
      final deletedTasks = _tasksFromMaps(taskMaps);

      // Capture all relationships touching the subtree
      final relRows = await txn.rawQuery('''
        SELECT parent_id, child_id FROM task_relationships
        WHERE parent_id IN ($placeholders) OR child_id IN ($placeholders)
      ''', [...subtreeIds, ...subtreeIds]);
      final deletedRelationships = relRows
          .map((r) => (parentId: r['parent_id'] as int, childId: r['child_id'] as int))
          .toList();

      // Capture all dependencies touching the subtree
      final depRows = await txn.rawQuery('''
        SELECT task_id, depends_on_id FROM task_dependencies
        WHERE task_id IN ($placeholders) OR depends_on_id IN ($placeholders)
      ''', [...subtreeIds, ...subtreeIds]);
      final deletedDependencies = depRows
          .map((r) => (taskId: r['task_id'] as int, dependsOnId: r['depends_on_id'] as int))
          .toList();

      // Enqueue sync events for each deleted task that has a sync_id
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final task in deletedTasks) {
        if (task.syncId != null) {
          await txn.insert('sync_queue', {
            'entity_type': 'task',
            'action': 'remove',
            'key1': task.syncId!,
            'key2': '',
            'created_at': now,
          });
        }
      }
      // Enqueue sync events for deleted relationships
      final relSyncRows = await txn.rawQuery('''
        SELECT t1.sync_id AS parent_sync_id, t2.sync_id AS child_sync_id
        FROM task_relationships tr
        JOIN tasks t1 ON tr.parent_id = t1.id
        JOIN tasks t2 ON tr.child_id = t2.id
        WHERE (tr.parent_id IN ($placeholders) OR tr.child_id IN ($placeholders))
          AND t1.sync_id IS NOT NULL AND t2.sync_id IS NOT NULL
      ''', [...subtreeIds, ...subtreeIds]);
      for (final row in relSyncRows) {
        await txn.insert('sync_queue', {
          'entity_type': 'relationship',
          'action': 'remove',
          'key1': row['parent_sync_id'] as String,
          'key2': row['child_sync_id'] as String,
          'created_at': now,
        });
      }
      // Enqueue sync events for deleted dependencies
      final depSyncRows = await txn.rawQuery('''
        SELECT t1.sync_id AS task_sync_id, t2.sync_id AS depends_on_sync_id
        FROM task_dependencies td
        JOIN tasks t1 ON td.task_id = t1.id
        JOIN tasks t2 ON td.depends_on_id = t2.id
        WHERE (td.task_id IN ($placeholders) OR td.depends_on_id IN ($placeholders))
          AND t1.sync_id IS NOT NULL AND t2.sync_id IS NOT NULL
      ''', [...subtreeIds, ...subtreeIds]);
      for (final row in depSyncRows) {
        await txn.insert('sync_queue', {
          'entity_type': 'dependency',
          'action': 'remove',
          'key1': row['task_sync_id'] as String,
          'key2': row['depends_on_sync_id'] as String,
          'created_at': now,
        });
      }

      // Capture schedules for all subtree tasks before CASCADE delete
      final scheduleRows = await txn.rawQuery(
        'SELECT * FROM task_schedules WHERE task_id IN ($placeholders)',
        subtreeIds.toList());
      final deletedSchedules = scheduleRows.map((m) => TaskSchedule.fromMap(m)).toList();
      // CR-fix M-38: enqueue schedule removal sync events — without this,
      // schedule docs remain as orphans in Firestore after subtree deletion.
      for (final schedule in deletedSchedules) {
        if (schedule.syncId != null) {
          await txn.insert('sync_queue', {
            'entity_type': 'schedule',
            'action': 'remove',
            'key1': schedule.syncId!,
            'key2': '',
            'created_at': now,
          });
        }
      }

      // Delete everything
      await txn.rawDelete(
        'DELETE FROM task_relationships WHERE parent_id IN ($placeholders) OR child_id IN ($placeholders)',
        [...subtreeIds, ...subtreeIds]);
      await txn.rawDelete(
        'DELETE FROM task_dependencies WHERE task_id IN ($placeholders) OR depends_on_id IN ($placeholders)',
        [...subtreeIds, ...subtreeIds]);
      await txn.rawDelete(
        'DELETE FROM tasks WHERE id IN ($placeholders)', subtreeIds.toList());

      return (
        deletedTasks: deletedTasks,
        deletedRelationships: deletedRelationships,
        deletedDependencies: deletedDependencies,
        deletedSchedules: deletedSchedules,
      );
    });
  }

  /// Restores a previously deleted subtree (inverse of deleteTaskSubtree).
  Future<void> restoreTaskSubtree({
    required List<Task> tasks,
    required List<({int parentId, int childId})> relationships,
    required List<({int taskId, int dependsOnId})> dependencies,
    List<TaskSchedule> schedules = const [],
  }) async {
    final db = await database;
    await db.transaction((txn) async {
      // Cancel pending sync deletion entries for all restored tasks
      for (final task in tasks) {
        if (task.syncId != null) {
          await txn.delete('sync_queue',
            where: "entity_type = 'task' AND action = 'remove' AND key1 = ?",
            whereArgs: [task.syncId]);
        }
      }

      // Re-insert tasks as 'pending' so they get re-pushed
      for (final task in tasks) {
        final map = task.toMap();
        map['sync_status'] = 'pending';
        await txn.insert('tasks', map);
      }
      await _relinkXpEventsInTxn(txn, tasks);

      // Build sync_id lookup for relationship/dependency sync queue cleanup
      final syncMap = <int, String>{};
      for (final task in tasks) {
        if (task.id != null && task.syncId != null) {
          syncMap[task.id!] = task.syncId!;
        }
      }
      // Also look up sync_ids for tasks outside the subtree that may have relationships
      final externalIds = <int>{};
      for (final rel in relationships) {
        if (!syncMap.containsKey(rel.parentId)) externalIds.add(rel.parentId);
        if (!syncMap.containsKey(rel.childId)) externalIds.add(rel.childId);
      }
      for (final dep in dependencies) {
        if (!syncMap.containsKey(dep.taskId)) externalIds.add(dep.taskId);
        if (!syncMap.containsKey(dep.dependsOnId)) externalIds.add(dep.dependsOnId);
      }
      if (externalIds.isNotEmpty) {
        final placeholders = externalIds.map((_) => '?').join(',');
        final rows = await txn.rawQuery(
          'SELECT id, sync_id FROM tasks WHERE id IN ($placeholders) AND sync_id IS NOT NULL',
          externalIds.toList());
        for (final r in rows) {
          syncMap[r['id'] as int] = r['sync_id'] as String;
        }
      }

      final now = DateTime.now().millisecondsSinceEpoch;

      for (final rel in relationships) {
        await txn.rawInsert(
          'INSERT OR IGNORE INTO task_relationships (parent_id, child_id) VALUES (?, ?)',
          [rel.parentId, rel.childId]);
        // Cancel removal and enqueue addition for synced pairs
        final pSyncId = syncMap[rel.parentId];
        final cSyncId = syncMap[rel.childId];
        if (pSyncId != null && cSyncId != null) {
          await txn.delete('sync_queue',
            where: "entity_type = 'relationship' AND action = 'remove' AND key1 = ? AND key2 = ?",
            whereArgs: [pSyncId, cSyncId]);
          await txn.insert('sync_queue', {
            'entity_type': 'relationship', 'action': 'add',
            'key1': pSyncId, 'key2': cSyncId, 'created_at': now,
          });
        }
      }
      for (final dep in dependencies) {
        await txn.rawInsert(
          'INSERT OR IGNORE INTO task_dependencies (task_id, depends_on_id) VALUES (?, ?)',
          [dep.taskId, dep.dependsOnId]);
        final tSyncId = syncMap[dep.taskId];
        final dSyncId = syncMap[dep.dependsOnId];
        if (tSyncId != null && dSyncId != null) {
          await txn.delete('sync_queue',
            where: "entity_type = 'dependency' AND action = 'remove' AND key1 = ? AND key2 = ?",
            whereArgs: [tSyncId, dSyncId]);
          await txn.insert('sync_queue', {
            'entity_type': 'dependency', 'action': 'add',
            'key1': tSyncId, 'key2': dSyncId, 'created_at': now,
          });
        }
      }

      // Restore schedules for all subtree tasks
      for (final s in schedules) {
        final taskSyncId = syncMap[s.taskId];
        await _restoreSchedulesInTxn(txn, [s], taskSyncId);
      }
    });
  }

  /// Deletes all local tasks, relationships, dependencies, and sync queue.
  /// Used when the user chooses "Replace with cloud data" on first sign-in.
  Future<void> deleteAllLocalData() async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('sync_queue');
      await txn.delete('xp_events');
      await txn.delete('todays_five_state');
      await txn.delete('todays_five_deadline_suppressed');
      await txn.delete('task_schedules');
      await txn.delete('task_dependencies');
      await txn.delete('task_relationships');
      await txn.delete('tasks');
    });
  }

  // --- Sync-related methods ---

  /// Returns all tasks with sync_status = 'pending'.
  Future<List<Task>> getPendingTasks() async {
    final db = await database;
    final maps = await db.query('tasks', where: "sync_status = 'pending'");
    return _tasksFromMaps(maps);
  }

  /// Marks tasks as synced by their IDs.
  Future<void> markTasksSynced(List<int> taskIds) async {
    if (taskIds.isEmpty) return;
    final db = await database;
    final placeholders = taskIds.map((_) => '?').join(',');
    await db.rawUpdate(
      "UPDATE tasks SET sync_status = 'synced' WHERE id IN ($placeholders)",
      taskIds,
    );
  }

  /// Drains and returns all entries from the sync_queue, deleting them.
  /// Returns all pending sync queue entries without deleting them.
  Future<List<Map<String, dynamic>>> peekSyncQueue() async {
    final db = await database;
    return db.query('sync_queue', orderBy: 'id ASC');
  }

  /// Deletes a single sync queue entry by its row ID.
  Future<void> deleteSyncQueueEntry(int id) async {
    final db = await database;
    await db.delete('sync_queue', where: 'id = ?', whereArgs: [id]);
  }

  /// Reads and deletes all sync queue entries atomically.
  /// @deprecated Use peekSyncQueue + deleteSyncQueueEntry for safe processing.
  Future<List<Map<String, dynamic>>> drainSyncQueue() async {
    final db = await database;
    return db.transaction((txn) async {
      final rows = await txn.query('sync_queue', orderBy: 'id ASC');
      if (rows.isNotEmpty) {
        await txn.delete('sync_queue');
      }
      return rows;
    });
  }

  /// Returns the set of composite keys for pending 'add' entries in sync_queue
  /// for the given entity type. Used during pull reconciliation to avoid
  /// deleting locally-queued entities that haven't been pushed yet.
  ///
  /// Key format depends on entity type:
  /// - 'relationship': 'parentSyncId:childSyncId' (key1:key2)
  /// - 'dependency': 'taskSyncId:dependsOnSyncId' (key1:key2)
  /// - 'schedule': 'scheduleSyncId' (key1 only)
  /// - 'xp_event': 'xpEventSyncId' (key1 only)
  Future<Set<String>> getPendingSyncAddKeys(String entityType) async {
    final db = await database;
    final rows = await db.query('sync_queue',
      columns: ['key1', 'key2'],
      where: "entity_type = ? AND action = 'add'",
      whereArgs: [entityType]);
    if (entityType == 'schedule' || entityType == 'xp_event') {
      return rows.map((r) => r['key1'] as String).toSet();
    }
    return rows.map((r) => '${r['key1']}:${r['key2']}').toSet();
  }

  /// Finds a task by its sync_id. Returns null if not found.
  Future<Task?> getTaskBySyncId(String syncId) async {
    final db = await database;
    final maps = await db.query('tasks', where: 'sync_id = ?', whereArgs: [syncId]);
    if (maps.isEmpty) return null;
    return Task.fromMap(maps.first);
  }

  /// Upserts a task from a remote source (sync pull).
  /// If a task with the same sync_id exists and remote is newer, updates it.
  /// If no task with that sync_id exists, inserts it.
  /// Returns true if a change was made.
  Future<bool> upsertFromRemote(Task remoteTask) async {
    final db = await database;
    final existing = await db.query('tasks', where: 'sync_id = ?', whereArgs: [remoteTask.syncId]);
    if (existing.isEmpty) {
      // Insert new task from remote
      final map = remoteTask.toMap();
      map.remove('id'); // let local DB assign ID
      map['sync_status'] = 'synced';
      await db.insert('tasks', map);
      return true;
    } else {
      final local = Task.fromMap(existing.first);
      if (remoteTask.updatedAt != null &&
          (local.updatedAt == null || remoteTask.updatedAt! > local.updatedAt!)) {
        // Remote is newer — update local
        final map = remoteTask.toMap();
        map.remove('id'); // keep local ID
        map['sync_status'] = 'synced';
        await db.update('tasks', map, where: 'id = ?', whereArgs: [local.id]);
        return true;
      }
      return false; // local is newer or same
    }
  }

  /// Returns the sync_ids of every local task that has one.
  // CR-fix I-49: used by the full-pull task reconciliation to find local tasks
  // that no longer exist remotely (deleted on another device).
  Future<List<String>> getAllTaskSyncIds() async {
    final db = await database;
    final rows = await db.query('tasks',
        columns: ['sync_id'], where: 'sync_id IS NOT NULL');
    return rows.map((r) => r['sync_id'] as String).toList();
  }

  /// Returns the sync_ids of tasks pending push (locally created/edited).
  // CR-fix I-49: guards the delta/full-pull deletion path so a task that was
  // just re-created locally (not yet pushed) isn't dropped by a stale tombstone
  // or by absence from a remote set — mirrors getPendingSyncAddKeys for edges.
  Future<Set<String>> getPendingTaskSyncIds() async {
    final db = await database;
    final rows = await db.query('tasks',
        columns: ['sync_id'],
        where: "sync_status = 'pending' AND sync_id IS NOT NULL");
    return rows.map((r) => r['sync_id'] as String).toSet();
  }

  /// Removes a task in response to a remote deletion (tombstone / absence on
  /// full pull). Does NOT enqueue a sync deletion — we are applying remote
  /// state, mirroring [removeRelationshipFromRemote]. Returns true if a row was
  /// removed. Edges/deps/schedules cascade via ON DELETE CASCADE; the today's-5
  /// tables have no FK, so they are cleaned explicitly to avoid orphans.
  Future<bool> deleteTaskBySyncId(String syncId) async {
    final db = await database;
    return await db.transaction((txn) async {
      final rows = await txn.query('tasks',
          columns: ['id'], where: 'sync_id = ?', whereArgs: [syncId]);
      if (rows.isEmpty) return false;
      final id = rows.first['id'] as int;
      await txn.delete('todays_five_state',
          where: 'task_id = ?', whereArgs: [id]);
      await txn.delete('todays_five_deadline_suppressed',
          where: 'task_id = ?', whereArgs: [id]);
      await txn.delete('tasks', where: 'id = ?', whereArgs: [id]);
      return true;
    });
  }

  /// Returns all relationships as (parentSyncId, childSyncId) pairs.
  Future<List<({String parentSyncId, String childSyncId})>> getAllRelationshipsWithSyncIds() async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT p.sync_id AS parent_sync_id, c.sync_id AS child_sync_id
      FROM task_relationships tr
      INNER JOIN tasks p ON tr.parent_id = p.id
      INNER JOIN tasks c ON tr.child_id = c.id
      WHERE p.sync_id IS NOT NULL AND c.sync_id IS NOT NULL
    ''');
    return rows.map((r) => (
      parentSyncId: r['parent_sync_id'] as String,
      childSyncId: r['child_sync_id'] as String,
    )).toList();
  }

  /// Returns all dependencies as (taskSyncId, dependsOnSyncId) pairs.
  Future<List<({String taskSyncId, String dependsOnSyncId})>> getAllDependenciesWithSyncIds() async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT t.sync_id AS task_sync_id, d.sync_id AS depends_on_sync_id
      FROM task_dependencies td
      INNER JOIN tasks t ON td.task_id = t.id
      INNER JOIN tasks d ON td.depends_on_id = d.id
      WHERE t.sync_id IS NOT NULL AND d.sync_id IS NOT NULL
    ''');
    return rows.map((r) => (
      taskSyncId: r['task_sync_id'] as String,
      dependsOnSyncId: r['depends_on_sync_id'] as String,
    )).toList();
  }

  /// Returns true if adding a relationship (by sync_ids) would create a cycle.
  Future<bool> wouldRelationshipCreateCycle(String parentSyncId, String childSyncId) async {
    final db = await database;
    final parentRows = await db.query('tasks', columns: ['id'], where: 'sync_id = ?', whereArgs: [parentSyncId]);
    final childRows = await db.query('tasks', columns: ['id'], where: 'sync_id = ?', whereArgs: [childSyncId]);
    if (parentRows.isEmpty || childRows.isEmpty) return false;
    final parentId = parentRows.first['id'] as int;
    final childId = childRows.first['id'] as int;
    // Would adding child→parent path create a cycle? Check if parent is already reachable from child.
    return hasPath(childId, parentId);
  }

  /// Returns true if adding a dependency (by sync_ids) would create a cycle.
  Future<bool> wouldDependencyCreateCycle(String taskSyncId, String dependsOnSyncId) async {
    final db = await database;
    final taskRows = await db.query('tasks', columns: ['id'], where: 'sync_id = ?', whereArgs: [taskSyncId]);
    final depRows = await db.query('tasks', columns: ['id'], where: 'sync_id = ?', whereArgs: [dependsOnSyncId]);
    if (taskRows.isEmpty || depRows.isEmpty) return false;
    final taskId = taskRows.first['id'] as int;
    final depId = depRows.first['id'] as int;
    return hasDependencyPath(depId, taskId);
  }

  /// Upserts a relationship from remote using sync_ids.
  Future<void> upsertRelationshipFromRemote(String parentSyncId, String childSyncId) async {
    final db = await database;
    final parentRows = await db.query('tasks', columns: ['id'], where: 'sync_id = ?', whereArgs: [parentSyncId]);
    final childRows = await db.query('tasks', columns: ['id'], where: 'sync_id = ?', whereArgs: [childSyncId]);
    if (parentRows.isEmpty || childRows.isEmpty) return;
    final parentId = parentRows.first['id'] as int;
    final childId = childRows.first['id'] as int;
    await db.rawInsert(
      'INSERT OR IGNORE INTO task_relationships (parent_id, child_id) VALUES (?, ?)',
      [parentId, childId],
    );
  }

  /// Removes a relationship from remote using sync_ids.
  Future<void> removeRelationshipFromRemote(String parentSyncId, String childSyncId) async {
    final db = await database;
    final parentRows = await db.query('tasks', columns: ['id'], where: 'sync_id = ?', whereArgs: [parentSyncId]);
    final childRows = await db.query('tasks', columns: ['id'], where: 'sync_id = ?', whereArgs: [childSyncId]);
    if (parentRows.isEmpty || childRows.isEmpty) return;
    await db.delete('task_relationships',
      where: 'parent_id = ? AND child_id = ?',
      whereArgs: [parentRows.first['id'], childRows.first['id']]);
  }

  /// Upserts a dependency from remote using sync_ids.
  Future<void> upsertDependencyFromRemote(String taskSyncId, String dependsOnSyncId) async {
    final db = await database;
    final taskRows = await db.query('tasks', columns: ['id'], where: 'sync_id = ?', whereArgs: [taskSyncId]);
    final depRows = await db.query('tasks', columns: ['id'], where: 'sync_id = ?', whereArgs: [dependsOnSyncId]);
    if (taskRows.isEmpty || depRows.isEmpty) return;
    await db.rawInsert(
      'INSERT OR IGNORE INTO task_dependencies (task_id, depends_on_id) VALUES (?, ?)',
      [taskRows.first['id'], depRows.first['id']],
    );
  }

  /// Removes a dependency from remote using sync_ids.
  Future<void> removeDependencyFromRemote(String taskSyncId, String dependsOnSyncId) async {
    final db = await database;
    final taskRows = await db.query('tasks', columns: ['id'], where: 'sync_id = ?', whereArgs: [taskSyncId]);
    final depRows = await db.query('tasks', columns: ['id'], where: 'sync_id = ?', whereArgs: [dependsOnSyncId]);
    if (taskRows.isEmpty || depRows.isEmpty) return;
    await db.delete('task_dependencies',
      where: 'task_id = ? AND depends_on_id = ?',
      whereArgs: [taskRows.first['id'], depRows.first['id']]);
  }

  /// Returns all tasks (including completed/skipped) that have a sync_id.
  Future<List<Task>> getAllTasksWithSyncId() async {
    final db = await database;
    final maps = await db.query('tasks', where: 'sync_id IS NOT NULL');
    return _tasksFromMaps(maps);
  }

  // --- Today's 5 state methods ---

  final _todaysFiveRevision = ValueNotifier<int>(0);

  /// Changes after each local write to Today's 5 or its removals. Pinning a
  /// task from All Tasks writes here without notifying [TaskProvider]
  /// listeners. Pulling changes from another device can leave this value as it
  /// is; pulled changes reach the UI through `SyncService.onDataChanged`.
  ValueListenable<int> get todaysFiveRevision => _todaysFiveRevision;

  /// Counts the tasks in Today's 5 that still have to be done today.
  ///
  /// Tasks due today count even before the Today tab has loaded and pinned
  /// them, unless they were removed for the day. Whether a task is done is read
  /// from the task itself, because the Today tab saves its own `is_completed`
  /// flag only after the task has changed.
  Future<int> getTodaysFivePendingCount() async {
    final now = DateTime.now();
    final today = '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
    final ids = (await getTodaysFiveTaskAndPinIds(today)).taskIds;
    if (await hasDeadlineDueToday(now: now)) {
      final dueToday = await getDeadlinePinLeafIds(now: now);
      final removed = await getDeadlineSuppressedIds(today);
      ids.addAll(dueToday.difference(removed));
    }
    if (ids.isEmpty) return 0;
    final leaves = await getAllLeafTasks();
    return leaves
        .where((task) => ids.contains(task.id) && !task.isWorkedOnToday)
        .length;
  }

  /// SharedPreferences key holding the epoch-ms of the last LOCAL Today's 5
  /// save. It is the last-writer-wins authority for pin state in
  /// [upsertTodaysFiveFromRemote]. Stamped centrally by [saveTodaysFiveState]
  /// (below). Public so [SyncService] reads the same key without duplicating
  /// the string.
  static const prefsKeyTodaysFivePersistedAt = 'sync_todays_five_persisted_at';

  /// Saves Today's 5 state to the DB, replacing any existing data for [date].
  Future<void> saveTodaysFiveState({
    required String date,
    required List<int> taskIds,
    required Set<int> completedIds,
    required Set<int> workedOnIds,
    Set<int> pinnedIds = const {},
  }) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('todays_five_state', where: 'date = ?', whereArgs: [date]);
      for (var i = 0; i < taskIds.length; i++) {
        final id = taskIds[i];
        await txn.insert('todays_five_state', {
          'date': date,
          'task_id': id,
          'is_completed': completedIds.contains(id) ? 1 : 0,
          'is_worked_on': workedOnIds.contains(id) ? 1 : 0,
          'sort_order': i,
          'is_pinned': pinnedIds.contains(id) ? 1 : 0,
        });
      }
    });
    // Stamp the LWW timestamp on EVERY local Today's 5 save — mirrors how
    // _dirtyFields() stamps updated_at on task writes. Bug fix (Codex P2):
    // previously only the Today screen's persist path stamped this (via
    // SyncService.onTodaysFivePersisted); pins/unpins from All Tasks and Add
    // Task saved without stamping, so localPersistedAt stayed stale — a pull
    // arriving before the debounced push judged the remote newer and discarded
    // the local pin change. Centralising it here guarantees no path is missed.
    // NOTE: upsertTodaysFiveFromRemote writes todays_five_state via its own txn
    // (not this method), so a remote merge correctly does NOT bump this.
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
        prefsKeyTodaysFivePersistedAt, DateTime.now().millisecondsSinceEpoch);
    _todaysFiveRevision.value++;
  }

  /// Deletes Today's 5 state for [date]. Debug/test only — used to simulate
  /// midnight rollover (forces first-generation auto-pin on next load).
  /// Only called from debug UI (kDebugMode guard) and tests.
  Future<void> deleteTodaysFiveState(String date) async {
    final db = await database;
    await db.delete('todays_five_state', where: 'date = ?', whereArgs: [date]);
    _todaysFiveRevision.value++;
  }

  /// Loads Today's 5 state from the DB for [date]. Returns null if no data.
  Future<TodaysFiveData?> loadTodaysFiveState(String date) async {
    final db = await database;
    final rows = await db.query(
      'todays_five_state',
      where: 'date = ?',
      whereArgs: [date],
      orderBy: 'sort_order ASC',
    );
    if (rows.isEmpty) return null;
    final taskIds = <int>[];
    final completedIds = <int>{};
    final workedOnIds = <int>{};
    final pinnedIds = <int>{};
    for (final row in rows) {
      final taskId = row['task_id'] as int;
      taskIds.add(taskId);
      if (row['is_completed'] == 1) completedIds.add(taskId);
      if (row['is_worked_on'] == 1) workedOnIds.add(taskId);
      if (row['is_pinned'] == 1) pinnedIds.add(taskId);
    }
    return TodaysFiveData(
      date: date,
      taskIds: taskIds,
      completedIds: completedIds,
      workedOnIds: workedOnIds,
      pinnedIds: pinnedIds,
    );
  }

  /// Returns task IDs and pinned IDs for today's five.
  Future<({Set<int> taskIds, Set<int> pinnedIds})> getTodaysFiveTaskAndPinIds(String date) async {
    final db = await database;
    final rows = await db.query(
      'todays_five_state',
      columns: ['task_id', 'is_pinned'],
      where: 'date = ?',
      whereArgs: [date],
    );
    final taskIds = <int>{};
    final pinnedIds = <int>{};
    for (final row in rows) {
      final id = row['task_id'] as int;
      taskIds.add(id);
      if (row['is_pinned'] == 1) pinnedIds.add(id);
    }
    return (taskIds: taskIds, pinnedIds: pinnedIds);
  }

  /// Adds a task ID to the deadline-suppressed set for [date].
  /// Suppressed tasks won't be auto-pinned by deadline logic.
  Future<void> suppressDeadlineAutoPin(String date, int taskId) async {
    final db = await database;
    await db.insert('todays_five_deadline_suppressed',
        {'date': date, 'task_id': taskId},
        conflictAlgorithm: ConflictAlgorithm.ignore);
    _todaysFiveRevision.value++;
  }

  /// Removes a task ID from the deadline-suppressed set for [date].
  Future<void> unsuppressDeadlineAutoPin(String date, int taskId) async {
    final db = await database;
    await db.delete('todays_five_deadline_suppressed',
        where: 'date = ? AND task_id = ?', whereArgs: [date, taskId]);
    _todaysFiveRevision.value++;
  }

  /// Returns all suppressed deadline auto-pin task IDs for [date].
  Future<Set<int>> getDeadlineSuppressedIds(String date) async {
    final db = await database;
    final rows = await db.query('todays_five_deadline_suppressed',
        columns: ['task_id'], where: 'date = ?', whereArgs: [date]);
    return rows.map((r) => r['task_id'] as int).toSet();
  }

  /// Deletes suppression rows older than [today] to prevent unbounded growth.
  Future<void> purgeOldDeadlineSuppressed(String today) async {
    final db = await database;
    await db.delete('todays_five_deadline_suppressed',
        where: 'date < ?', whereArgs: [today]);
  }

  /// Returns Today's 5 state for [date] with sync_ids instead of local IDs.
  /// Used by SyncService to push state to Firestore.
  Future<List<Map<String, dynamic>>> getTodaysFiveStateWithSyncIds(String date) async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT t.sync_id, s.is_completed, s.is_worked_on, s.is_pinned, s.sort_order
      FROM todays_five_state s
      JOIN tasks t ON t.id = s.task_id
      WHERE s.date = ? AND t.sync_id IS NOT NULL
      ORDER BY s.sort_order ASC
    ''', [date]);
    return rows.map((r) => {
      'task_sync_id': r['sync_id'] as String,
      'is_completed': (r['is_completed'] as int) == 1,
      'is_worked_on': (r['is_worked_on'] as int) == 1,
      'is_pinned': (r['is_pinned'] as int) == 1,
      'sort_order': r['sort_order'] as int,
    }).toList();
  }

  /// Returns the sync_ids of tasks deadline-suppressed for [date] (skips tasks
  /// without a sync_id). Used to push the suppression set alongside Today's 5
  /// state so cross-device removals of due-today tasks are respected.
  Future<List<String>> getDeadlineSuppressedSyncIds(String date) async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT t.sync_id
      FROM todays_five_deadline_suppressed s
      JOIN tasks t ON t.id = s.task_id
      WHERE s.date = ? AND t.sync_id IS NOT NULL
    ''', [date]);
    return rows.map((r) => r['sync_id'] as String).toList();
  }

  /// Merges remote Today's 5 state into the local DB.
  /// - No local state: accept remote fully.
  /// - Both exist: use remote task list + sort order; OR-merge status bits
  ///   for tasks in both lists; append local-only pinned/completed tasks up
  ///   to max 5 slots.
  ///
  /// Returns true if the local DB was actually changed, false if already equal.
  ///
  /// [remoteSuppressedSyncIds] carries the pushing device's deadline-today
  /// suppressions (tasks the user removed despite being due today). Bug fix:
  /// without syncing these, a removal on one device bounced back — another
  /// device saw no suppression, re-auto-pinned the due-today task on its next
  /// reconcile, and pushed it back. Now a synced suppression is (a) written
  /// locally so our reconcile won't re-pin it, and (b) dropped from the merged
  /// state so the OR-merge's local-only-pinned append can't re-add it. A task
  /// the remote still lists as a member is treated as un-suppressed, so a
  /// re-pin on another device propagates too.
  ///
  /// [remoteUpdatedAt] / [localPersistedAt] drive last-writer-wins for pin
  /// state: when remote is newer its pin bit wins (so a cross-device unpin
  /// propagates); when local is newer the local pin is preserved. Completion
  /// and worked-on are always OR-merged (monotonic — undo is a local action).
  Future<bool> upsertTodaysFiveFromRemote(
    String date,
    List<Map<String, dynamic>> remoteEntries, {
    List<String> remoteSuppressedSyncIds = const [],
    int remoteUpdatedAt = 0,
    int localPersistedAt = 0,
  }) async {
    final db = await database;

    // Resolve remote entry sync_ids → local task IDs
    final resolved = <({int taskId, bool isCompleted, bool isWorkedOn, bool isPinned, int sortOrder})>[];
    for (final entry in remoteEntries) {
      final syncId = entry['task_sync_id'] as String;
      final rows = await db.query('tasks', columns: ['id'], where: 'sync_id = ?', whereArgs: [syncId]);
      if (rows.isEmpty) continue;
      resolved.add((
        taskId: rows.first['id'] as int,
        isCompleted: entry['is_completed'] as bool,
        isWorkedOn: entry['is_worked_on'] as bool,
        isPinned: entry['is_pinned'] as bool,
        sortOrder: entry['sort_order'] as int,
      ));
    }

    // Resolve remote suppressed sync_ids → local task IDs
    final remoteSuppressedIds = <int>{};
    for (final syncId in remoteSuppressedSyncIds) {
      final rows = await db.query('tasks', columns: ['id'], where: 'sync_id = ?', whereArgs: [syncId]);
      if (rows.isNotEmpty) remoteSuppressedIds.add(rows.first['id'] as int);
    }

    // Sync suppressions. Clear a local suppression for a remote member ONLY
    // when the remote is genuinely newer (a real cross-device re-pin). Bug fix
    // (PR #72 review): clearing unconditionally also wiped a just-written LOCAL
    // removal tombstone whenever the remote doc was merely STALE — it still
    // listed the task as a member because our unpin hadn't been pushed yet — so
    // a pull landing in that window resurrected the removal (the exact
    // bounce-back this set out to fix). A remote-suppressed task → suppress
    // locally regardless.
    final remoteIsNewer = remoteUpdatedAt >= localPersistedAt;
    final remoteIdSet = resolved.map((r) => r.taskId).toSet();
    if (remoteIsNewer) {
      for (final id in remoteIdSet) {
        await unsuppressDeadlineAutoPin(date, id);
      }
    }
    for (final id in remoteSuppressedIds) {
      await suppressDeadlineAutoPin(date, id);
    }

    if (resolved.isEmpty) {
      // No mergeable remote entries, but a synced suppression must still drop
      // the task from our local Today's 5 so the removal sticks here too.
      var changed = false;
      for (final id in remoteSuppressedIds) {
        final n = await db.delete('todays_five_state',
            where: 'date = ? AND task_id = ?', whereArgs: [date, id]);
        if (n > 0) changed = true;
      }
      return changed;
    }

    final localState = await loadTodaysFiveState(date);
    // Pin state uses last-writer-wins (remoteIsNewer, computed above) so a
    // cross-device unpin propagates instead of being resurrected by the OR-merge.
    final mergedList = <({int taskId, bool isCompleted, bool isWorkedOn, bool isPinned, int sortOrder})>[];

    if (localState == null) {
      mergedList.addAll(resolved);
    } else {
      // OR-merge completion/worked-on (monotonic); LWW for pins.
      for (final r in resolved) {
        mergedList.add((
          taskId: r.taskId,
          isCompleted: r.isCompleted || localState.completedIds.contains(r.taskId),
          isWorkedOn: r.isWorkedOn || localState.workedOnIds.contains(r.taskId),
          isPinned: remoteIsNewer
              ? r.isPinned
              : (r.isPinned || localState.pinnedIds.contains(r.taskId)),
          sortOrder: r.sortOrder,
        ));
      }
      // Append local-only pinned tasks (always preserved, up to maxSlots total).
      // NOTE: these are NOT dropped on a remote-newer merge — whole-doc LWW
      // can't tell "remote removed this" from "this is a fresh local pin the
      // remote hasn't seen yet", so dropping here would lose an unpushed local
      // pin whenever the remote was touched more recently for any reason. The
      // bounce-back of an intentional non-deadline removal (Codex P2) needs a
      // per-task removal tombstone (like deadline suppression), not this path.
      var nextOrder = mergedList.length;
      for (final localId in localState.taskIds) {
        if (mergedList.length >= maxSlots) break;
        if (remoteIdSet.contains(localId)) continue;
        if (!localState.pinnedIds.contains(localId)) continue;
        mergedList.add((
          taskId: localId,
          isCompleted: localState.completedIds.contains(localId),
          isWorkedOn: localState.workedOnIds.contains(localId),
          isPinned: true,
          sortOrder: nextOrder++,
        ));
      }
      // Append local-only completed (non-pinned) tasks up to 5 total
      for (final localId in localState.taskIds) {
        if (mergedList.length >= 5) break;
        if (remoteIdSet.contains(localId)) continue;
        if (localState.pinnedIds.contains(localId)) continue;
        if (!localState.completedIds.contains(localId)) continue;
        mergedList.add((
          taskId: localId,
          isCompleted: true,
          isWorkedOn: localState.workedOnIds.contains(localId),
          isPinned: false,
          sortOrder: nextOrder++,
        ));
      }
    }

    // Drop any task that is (now) deadline-suppressed for this date so a
    // cross-device removal of a due-today task sticks despite the OR-merge.
    final suppressedNow = await getDeadlineSuppressedIds(date);
    mergedList.removeWhere((m) => suppressedNow.contains(m.taskId));

    // Skip the write (and the resulting UI reload) if the merged state is
    // identical to what's already stored locally.
    if (localState != null) {
      final mergedTaskIds = mergedList.map((m) => m.taskId).toList();
      final mergedCompletedIds =
          mergedList.where((m) => m.isCompleted).map((m) => m.taskId).toSet();
      final mergedWorkedOnIds =
          mergedList.where((m) => m.isWorkedOn).map((m) => m.taskId).toSet();
      final mergedPinnedIds =
          mergedList.where((m) => m.isPinned).map((m) => m.taskId).toSet();
      if (listEquals(mergedTaskIds, localState.taskIds) &&
          setEquals(mergedCompletedIds, localState.completedIds) &&
          setEquals(mergedWorkedOnIds, localState.workedOnIds) &&
          setEquals(mergedPinnedIds, localState.pinnedIds)) {
        return false;
      }
    }

    await db.transaction((txn) async {
      await txn.delete('todays_five_state', where: 'date = ?', whereArgs: [date]);
      for (final m in mergedList) {
        await txn.insert('todays_five_state', {
          'date': date,
          'task_id': m.taskId,
          'is_completed': m.isCompleted ? 1 : 0,
          'is_worked_on': m.isWorkedOn ? 1 : 0,
          'is_pinned': m.isPinned ? 1 : 0,
          'sort_order': m.sortOrder,
        });
      }
    });
    return true;
  }

  /// Migrates Today's 5 state from SharedPreferences to the DB (idempotent).
  /// Only migrates if SharedPreferences has data AND the DB doesn't for that date.
  /// Clears SharedPreferences keys after a verified DB write.
  Future<void> migrateTodaysFiveFromPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final savedDate = prefs.getString('todays5_date');
    if (savedDate == null) return; // nothing to migrate

    // Check if DB already has data for this date (idempotent)
    final existing = await loadTodaysFiveState(savedDate);
    if (existing != null) {
      // Already migrated — just clean up prefs
      await prefs.remove('todays5_date');
      await prefs.remove('todays5_ids');
      await prefs.remove('todays5_completed');
      await prefs.remove('todays5_worked_on');
      return;
    }

    final savedIds = prefs.getStringList('todays5_ids') ?? [];
    if (savedIds.isEmpty) {
      // No task IDs to migrate — clean up
      await prefs.remove('todays5_date');
      await prefs.remove('todays5_ids');
      await prefs.remove('todays5_completed');
      await prefs.remove('todays5_worked_on');
      return;
    }

    final completedIds = (prefs.getStringList('todays5_completed') ?? [])
        .map(int.tryParse)
        .whereType<int>()
        .toSet();
    final workedOnIds = (prefs.getStringList('todays5_worked_on') ?? [])
        .map(int.tryParse)
        .whereType<int>()
        .toSet();
    final taskIds = savedIds.map(int.tryParse).whereType<int>().toList();

    // Write to DB
    await saveTodaysFiveState(
      date: savedDate,
      taskIds: taskIds,
      completedIds: completedIds,
      workedOnIds: workedOnIds,
    );

    // Verify DB write succeeded before clearing prefs
    final verify = await loadTodaysFiveState(savedDate);
    if (verify != null && verify.taskIds.isNotEmpty) {
      await prefs.remove('todays5_date');
      await prefs.remove('todays5_ids');
      await prefs.remove('todays5_completed');
      await prefs.remove('todays5_worked_on');
    }
  }

  /// Returns tasks completed or worked-on today, excluding the given IDs.
  Future<List<Task>> getTasksDoneToday({Set<int> excludeIds = const {}}) async {
    final db = await database;
    final now = DateTime.now();
    final startOfDay = DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
    final endOfDay = startOfDay + 86400000; // +24h in ms

    // Tasks where completed_at OR last_worked_at falls within today
    final maps = await db.rawQuery('''
      SELECT * FROM tasks
      WHERE (
        (completed_at >= ? AND completed_at < ?)
        OR (last_worked_at >= ? AND last_worked_at < ?)
      )
      ORDER BY COALESCE(completed_at, last_worked_at) DESC
    ''', [startOfDay, endOfDay, startOfDay, endOfDay]);

    final tasks = _tasksFromMaps(maps);
    if (excludeIds.isEmpty) return tasks;
    return tasks.where((t) => !excludeIds.contains(t.id)).toList();
  }

  // --- Schedule methods ---

  /// Returns all schedules for a given task.
  Future<List<TaskSchedule>> getSchedulesForTask(int taskId) async {
    final db = await database;
    final maps = await db.query('task_schedules',
      where: 'task_id = ?', whereArgs: [taskId],
      orderBy: 'day_of_week ASC');
    return maps.map((m) => TaskSchedule.fromMap(m)).toList();
  }

  /// Replaces all schedules for a task atomically.
  /// Deletes existing schedules, inserts new ones, and enqueues sync entries.
  Future<void> replaceSchedules(int taskId, List<TaskSchedule> schedules, {bool? isOverride}) async {
    final db = await database;
    await db.transaction((txn) async {
      final now = DateTime.now().millisecondsSinceEpoch;

      // Look up the task's sync_id for sync queue entries
      final taskRows = await txn.query('tasks',
        columns: ['sync_id'], where: 'id = ?', whereArgs: [taskId]);
      final taskSyncId = taskRows.isNotEmpty
          ? taskRows.first['sync_id'] as String? : null;

      // Enqueue removals for old schedules
      final oldRows = await txn.query('task_schedules',
        where: 'task_id = ?', whereArgs: [taskId]);
      for (final row in oldRows) {
        final oldSyncId = row['sync_id'] as String?;
        if (oldSyncId != null && taskSyncId != null) {
          await txn.insert('sync_queue', {
            'entity_type': 'schedule', 'action': 'remove',
            'key1': oldSyncId, 'key2': taskSyncId, 'created_at': now,
          });
        }
      }
      await txn.delete('task_schedules',
        where: 'task_id = ?', whereArgs: [taskId]);

      // Insert new schedules
      for (final s in schedules) {
        final newSyncId = _uuid.v4();
        await txn.insert('task_schedules', {
          'task_id': taskId,
          'schedule_type': 'weekly',
          'day_of_week': s.dayOfWeek,
          'sync_id': newSyncId,
          'updated_at': now,
        });
        if (taskSyncId != null) {
          await txn.insert('sync_queue', {
            'entity_type': 'schedule', 'action': 'add',
            'key1': newSyncId, 'key2': taskSyncId, 'created_at': now,
          });
        }
      }

      // Update override flag if specified
      if (isOverride != null) {
        await txn.update('tasks',
          {'is_schedule_override': isOverride ? 1 : 0, ..._dirtyFields()},
          where: 'id = ?', whereArgs: [taskId]);
      }
    });
  }

  /// Returns a map from scheduled-source task ID → list of leaf task IDs
  /// reachable from that source today. Each source is a task that has a
  /// schedule entry for today (directly scheduled). Leaf descendants are
  /// propagated through the same barrier logic as getScheduleBoostedLeafIds.
  ///
  /// Used by the reserved-slot algorithm to ensure equal representation
  /// across distinct scheduled sources regardless of descendant count.
  Future<Map<int, List<int>>> getScheduledSourceToLeafMap({DateTime? now}) async {
    final db = await database;
    final date = now ?? DateTime.now();
    final dayOfWeek = date.weekday;

    final rows = await db.rawQuery('''
      WITH
        schedule_barrier(task_id) AS (
          SELECT DISTINCT task_id FROM task_schedules
          UNION
          SELECT id FROM tasks WHERE is_schedule_override = 1
        ),
        scheduled_today(source_id) AS (
          SELECT task_id FROM task_schedules
          WHERE day_of_week = ?
        ),
        source_descendants(source_id, id) AS (
          SELECT source_id, source_id FROM scheduled_today
          UNION
          SELECT sd.source_id, tr.child_id
          FROM task_relationships tr
          INNER JOIN source_descendants sd ON tr.parent_id = sd.id
          WHERE tr.child_id NOT IN (SELECT task_id FROM schedule_barrier)
        )
      SELECT DISTINCT sd.source_id, sd.id AS leaf_id
      FROM source_descendants sd
      INNER JOIN tasks t ON sd.id = t.id
      WHERE t.completed_at IS NULL
      AND t.skipped_at IS NULL
      AND t.id NOT IN (
        SELECT DISTINCT tr2.parent_id FROM task_relationships tr2
        INNER JOIN tasks c ON tr2.child_id = c.id
        WHERE c.completed_at IS NULL AND c.skipped_at IS NULL
      )
    ''', [dayOfWeek]);

    final map = <int, List<int>>{};
    for (final row in rows) {
      final source = row['source_id'] as int;
      final leaf = row['leaf_id'] as int;
      map.putIfAbsent(source, () => []).add(leaf);
    }
    return map;
  }

  /// Returns the set of leaf task IDs that are schedule-boosted today.
  /// Includes both directly scheduled leaves and leaf descendants of
  /// scheduled non-leaf tasks (ancestor propagation).
  Future<Set<int>> getScheduleBoostedLeafIds({DateTime? now}) async {
    final db = await database;
    final date = now ?? DateTime.now();
    final dayOfWeek = date.weekday; // 1=Mon..7=Sun (ISO 8601)

    final rows = await db.rawQuery('''
      WITH
        schedule_barrier(task_id) AS (
          SELECT DISTINCT task_id FROM task_schedules
          UNION
          SELECT id FROM tasks WHERE is_schedule_override = 1
        ),
        scheduled_today(task_id) AS (
          SELECT task_id FROM task_schedules
          WHERE day_of_week = ?
        ),
        all_descendants(id) AS (
          SELECT task_id FROM scheduled_today
          UNION
          SELECT tr.child_id FROM task_relationships tr
          INNER JOIN all_descendants d ON tr.parent_id = d.id
          WHERE tr.child_id NOT IN (SELECT task_id FROM schedule_barrier)
        )
      SELECT DISTINCT d.id FROM all_descendants d
      INNER JOIN tasks t ON d.id = t.id
      WHERE t.completed_at IS NULL
      AND t.skipped_at IS NULL
      AND t.id NOT IN (
        SELECT DISTINCT tr2.parent_id FROM task_relationships tr2
        INNER JOIN tasks c ON tr2.child_id = c.id
        WHERE c.completed_at IS NULL AND c.skipped_at IS NULL
      )
    ''', [dayOfWeek]);

    return rows.map((r) => r['id'] as int).toSet();
  }

  /// Returns the subset of [taskIds] that are effectively scheduled today —
  /// either directly or via inheritance from an ancestor. Unlike
  /// getScheduleBoostedLeafIds, this works for any task (parent or leaf).
  Future<Set<int>> getEffectiveScheduledTodayIds(List<int> taskIds, {DateTime? now}) async {
    if (taskIds.isEmpty) return {};
    final db = await database;
    final date = now ?? DateTime.now();
    final dayOfWeek = date.weekday;
    final placeholders = List.filled(taskIds.length, '?').join(',');

    final rows = await db.rawQuery('''
      WITH RECURSIVE
        schedule_barrier(task_id) AS (
          SELECT DISTINCT task_id FROM task_schedules
          UNION
          SELECT id FROM tasks WHERE is_schedule_override = 1
        ),
        -- Walk up ancestor chain from each target task, stopping at schedule barriers
        target_ancestors(target_id, ancestor_id) AS (
          -- Base: each task is its own ancestor
          SELECT id, id FROM tasks WHERE id IN ($placeholders)
          UNION
          SELECT ta.target_id, tr.parent_id
          FROM target_ancestors ta
          INNER JOIN task_relationships tr ON tr.child_id = ta.ancestor_id
          -- Stop climbing when we hit a schedule barrier
          WHERE ta.ancestor_id NOT IN (SELECT task_id FROM schedule_barrier)
        )
      SELECT DISTINCT ta.target_id AS id
      FROM target_ancestors ta
      INNER JOIN task_schedules ts ON ts.task_id = ta.ancestor_id
      WHERE ts.day_of_week = ?
    ''', [...taskIds, dayOfWeek]);

    return rows.map((r) => r['id'] as int).toSet();
  }

  /// Returns which ancestors contribute schedules to this task, with their
  /// names and days. Used by the UI to show "Inherited from: X, Y".
  Future<List<({int id, String name, Set<int> days})>> getScheduleSources(int taskId) async {
    final db = await database;
    final rows = await db.rawQuery('''
      WITH RECURSIVE
        schedule_barrier(task_id) AS (
          SELECT DISTINCT task_id FROM task_schedules
          UNION
          SELECT id FROM tasks WHERE is_schedule_override = 1
        ),
        ancestors(id) AS (
          SELECT tr.parent_id FROM task_relationships tr
          WHERE tr.child_id = ?
          UNION
          SELECT tr.parent_id FROM task_relationships tr
          INNER JOIN ancestors a ON tr.child_id = a.id
          WHERE a.id NOT IN (SELECT task_id FROM schedule_barrier)
        ),
        nearest_scheduled(id) AS (
          SELECT id FROM ancestors
          WHERE id IN (SELECT task_id FROM schedule_barrier)
        )
      SELECT ns.id, t.name, ts.day_of_week
      FROM nearest_scheduled ns
      INNER JOIN tasks t ON ns.id = t.id
      INNER JOIN task_schedules ts ON ns.id = ts.task_id
      ORDER BY t.name, ts.day_of_week
    ''', [taskId]);

    final map = <int, ({int id, String name, Set<int> days})>{};
    for (final row in rows) {
      final id = row['id'] as int;
      final name = row['name'] as String;
      final day = row['day_of_week'] as int;
      if (map.containsKey(id)) {
        map[id]!.days.add(day);
      } else {
        map[id] = (id: id, name: name, days: {day});
      }
    }
    return map.values.toList();
  }

  /// Returns the days this task would inherit from ancestors, ignoring
  /// the task's own schedules/override flag. Used by the UI to show
  /// what the task falls back to if its override is cleared.
  Future<Set<int>> getInheritedScheduleDays(int taskId) async {
    final db = await database;
    final rows = await db.rawQuery('''
      WITH RECURSIVE
        schedule_barrier(task_id) AS (
          SELECT DISTINCT task_id FROM task_schedules
          UNION
          SELECT id FROM tasks WHERE is_schedule_override = 1
        ),
        ancestors(id) AS (
          SELECT tr.parent_id FROM task_relationships tr
          WHERE tr.child_id = ?
          UNION
          SELECT tr.parent_id FROM task_relationships tr
          INNER JOIN ancestors a ON tr.child_id = a.id
          WHERE a.id NOT IN (SELECT task_id FROM schedule_barrier)
        ),
        nearest_scheduled(id) AS (
          SELECT id FROM ancestors
          WHERE id IN (SELECT task_id FROM schedule_barrier)
        )
      SELECT DISTINCT ts.day_of_week
      FROM nearest_scheduled ns
      INNER JOIN task_schedules ts ON ns.id = ts.task_id
    ''', [taskId]);
    return rows.map((r) => r['day_of_week'] as int).toSet();
  }

  /// Returns the effective scheduled days for a task.
  /// If the task has its own schedules, returns those days (it's overriding).
  /// Otherwise, walks up ancestors and collects days from the nearest
  /// ancestors that have their own schedules (inheritance with barrier).
  Future<Set<int>> getEffectiveScheduleDays(int taskId) async {
    final db = await database;

    // Check if task has its own schedules or explicit override flag
    final taskRow = await db.query('tasks',
      columns: ['is_schedule_override'],
      where: 'id = ?', whereArgs: [taskId]);
    final isOverride = taskRow.isNotEmpty &&
        (taskRow.first['is_schedule_override'] as int) == 1;

    final ownRows = await db.query('task_schedules',
      columns: ['day_of_week'],
      where: 'task_id = ?', whereArgs: [taskId]);

    // If task has own schedules or explicit override, return own days (may be empty)
    if (ownRows.isNotEmpty || isOverride) {
      return ownRows.map((r) => r['day_of_week'] as int).toSet();
    }

    // Walk up ancestors, stopping at schedule barriers
    final rows = await db.rawQuery('''
      WITH RECURSIVE
        schedule_barrier(task_id) AS (
          SELECT DISTINCT task_id FROM task_schedules
          UNION
          SELECT id FROM tasks WHERE is_schedule_override = 1
        ),
        ancestors(id) AS (
          SELECT tr.parent_id FROM task_relationships tr
          WHERE tr.child_id = ?
          UNION
          SELECT tr.parent_id FROM task_relationships tr
          INNER JOIN ancestors a ON tr.child_id = a.id
          WHERE a.id NOT IN (SELECT task_id FROM schedule_barrier)
        ),
        nearest_scheduled(id) AS (
          SELECT id FROM ancestors
          WHERE id IN (SELECT task_id FROM schedule_barrier)
        )
      SELECT DISTINCT ts.day_of_week
      FROM nearest_scheduled ns
      INNER JOIN task_schedules ts ON ns.id = ts.task_id
    ''', [taskId]);

    return rows.map((r) => r['day_of_week'] as int).toSet();
  }

  /// Returns schedule data by sync_id (for pushing to Firestore).
  Future<Map<String, dynamic>?> getScheduleBySyncId(String syncId) async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT ts.*, t.sync_id AS task_sync_id
      FROM task_schedules ts
      INNER JOIN tasks t ON ts.task_id = t.id
      WHERE ts.sync_id = ?
    ''', [syncId]);
    if (rows.isEmpty) return null;
    return rows.first;
  }

  /// Upserts a schedule from remote Firestore data.
  Future<void> upsertScheduleFromRemote(Map<String, dynamic> data) async {
    final db = await database;
    final syncId = data['sync_id'] as String;
    final taskSyncId = data['task_sync_id'] as String;

    // Resolve task sync_id to local ID
    final taskRows = await db.query('tasks',
      columns: ['id'], where: 'sync_id = ?', whereArgs: [taskSyncId]);
    if (taskRows.isEmpty) return; // task doesn't exist locally
    final taskId = taskRows.first['id'] as int;

    final existing = await db.query('task_schedules',
      where: 'sync_id = ?', whereArgs: [syncId]);

    final values = {
      'task_id': taskId,
      'schedule_type': 'weekly',
      'day_of_week': data['day_of_week'],
      'sync_id': syncId,
      'updated_at': data['updated_at'],
    };

    if (existing.isEmpty) {
      await db.insert('task_schedules', values);
    } else {
      await db.update('task_schedules', values,
        where: 'sync_id = ?', whereArgs: [syncId]);
    }
  }

  /// Deletes a schedule by its sync_id (used during pull reconciliation).
  Future<void> deleteScheduleBySyncId(String syncId) async {
    final db = await database;
    await db.delete('task_schedules', where: 'sync_id = ?', whereArgs: [syncId]);
  }

  /// Returns all schedule sync_ids (for pull reconciliation).
  Future<List<String>> getAllScheduleSyncIds() async {
    final db = await database;
    final rows = await db.query('task_schedules',
      columns: ['sync_id'], where: 'sync_id IS NOT NULL');
    return rows.map((r) => r['sync_id'] as String).toList();
  }

  /// Returns all schedules with task sync_ids (for initial migration push).
  Future<List<Map<String, dynamic>>> getAllSchedulesWithTaskSyncIds() async {
    final db = await database;
    return db.rawQuery('''
      SELECT ts.*, t.sync_id AS task_sync_id
      FROM task_schedules ts
      INNER JOIN tasks t ON ts.task_id = t.id
      WHERE ts.sync_id IS NOT NULL AND t.sync_id IS NOT NULL
    ''');
  }

  /// Returns true if the given task has any schedules.
  Future<bool> hasSchedules(int taskId) async {
    final db = await database;
    final result = await db.rawQuery(
      'SELECT 1 FROM task_schedules WHERE task_id = ? LIMIT 1',
      [taskId]);
    return result.isNotEmpty;
  }

  Future<bool> isScheduleOverride(int taskId) async {
    final db = await database;
    final rows = await db.query('tasks',
      columns: ['is_schedule_override'],
      where: 'id = ?', whereArgs: [taskId]);
    if (rows.isEmpty) return false;
    return (rows.first['is_schedule_override'] as int) == 1;
  }

  // --- XP / Progression methods ---

  /// Inserts an XP event and queues it for sync. Returns the row ID.
  ///
  /// There is at most one event per event type, task and date: an event that
  /// already exists is left alone and its row ID is returned. So the "all
  /// Today's 5 complete" bonus counts once a day however often it is awarded.
  Future<int> insertXpEvent({
    required String eventType,
    required int xpAmount,
    int? taskId,
    required String date,
  }) async {
    final db = await database;
    return db.transaction(
        (txn) => _insertXpEventTxn(txn, eventType, xpAmount, taskId, date));
  }

  Future<int> _insertXpEventTxn(Transaction txn, String eventType, int xpAmount,
      int? taskId, String date) async {
    final syncId = await _xpEventSyncId(txn, eventType, taskId, date);
    final existing = await txn.query('xp_events',
        columns: ['id'], where: 'sync_id = ?', whereArgs: [syncId]);
    if (existing.isNotEmpty) return existing.first['id'] as int;
    final rowId = await txn.insert('xp_events', {
      'event_type': eventType,
      'xp_amount': xpAmount,
      'task_id': taskId,
      'date': date,
      'created_at': DateTime.now().millisecondsSinceEpoch,
      'sync_id': syncId,
    });
    // An undo followed by a redo reuses the sync id, so drop the pending
    // removal from the undo before queueing the add.
    await txn.delete('sync_queue',
        where: "entity_type = 'xp_event' AND action = 'remove' AND key1 = ?",
        whereArgs: [syncId]);
    await txn.insert('sync_queue', {
      'entity_type': 'xp_event', 'action': 'add', 'key1': syncId, 'key2': '',
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
    return rowId;
  }

  /// Sync id for the XP event of [eventType] on [taskId] and [date], e.g. a
  /// task with sync id `abc` marked "Done today" on 2026-10-07 always gets
  /// `uuidv5("worked_on|abc|2026-10-07")`.
  ///
  /// Every device derives the same id for the same event, so two devices that
  /// backfill the same history, or award the same action, write one Firestore
  /// document instead of two.
  Future<String> _xpEventSyncId(
      DatabaseExecutor ex, String eventType, int? taskId, String date) async {
    var taskKey = '';
    if (taskId != null) {
      final rows = await ex.query('tasks',
          columns: ['sync_id'], where: 'id = ?', whereArgs: [taskId]);
      taskKey = (rows.isEmpty ? null : rows.first['sync_id'] as String?) ??
          'local-$taskId';
    }
    return _xpSyncIdFor(eventType, taskKey, date);
  }

  static String _xpSyncIdFor(String eventType, String taskKey, String date) =>
      _uuid.v5(Namespace.url.value, '$eventType|$taskKey|$date');

  /// Links the XP events of the restored [tasks] to them again.
  ///
  /// Deleting a task sets `task_id` to null on its XP events. An event belongs
  /// to a task if the sync id made from that task's key matches the event's.
  Future<void> _relinkXpEventsInTxn(Transaction txn, List<Task> tasks) async {
    final unlinked = await txn.query('xp_events',
        columns: ['id', 'event_type', 'date', 'sync_id'],
        where: 'task_id IS NULL AND event_type != ?',
        whereArgs: [XpEventType.todaysFiveComplete]);
    for (final event in unlinked) {
      for (final task in tasks) {
        // An event earned before the task had a sync id uses the local key.
        final taskKeys = [if (task.syncId != null) task.syncId!, 'local-${task.id}'];
        final isOwner = taskKeys.any((key) =>
            _xpSyncIdFor(event['event_type'] as String, key,
                event['date'] as String) ==
            event['sync_id']);
        if (!isOwner) continue;
        await txn.update('xp_events', {'task_id': task.id},
            where: 'id = ?', whereArgs: [event['id']]);
        break;
      }
    }
  }

  /// Deletes the [eventType] XP event(s) of [taskId] on [date], or on every
  /// date when [date] is null. Used for undo (e.g. uncompleting a task
  /// revokes the XP).
  Future<int> deleteXpEventsForTask(int taskId, String eventType, String? date) {
    if (date == null) {
      return _deleteXpEventsAndQueue(
          'task_id = ? AND event_type = ?', [taskId, eventType]);
    }
    return _deleteXpEventsAndQueue(
        'task_id = ? AND event_type = ? AND date = ?',
        [taskId, eventType, date]);
  }

  Future<int> deleteStartXpForTask(int taskId, int startedAt) {
    final date = _dateKey(DateTime.fromMillisecondsSinceEpoch(startedAt));
    // Start and completion can share bonus rows on the same day.
    return _deleteXpEventsAndQueue('''
      task_id = ? AND date = ? AND (
        event_type = ? OR (
          event_type IN (?, ?) AND NOT EXISTS (
            SELECT 1 FROM xp_events
            WHERE task_id = ? AND date = ? AND event_type IN (?, ?)
          )
        )
      )
    ''', [
      taskId, date, XpEventType.taskStarted,
      XpEventType.todaysFiveBonus, XpEventType.highPriorityBonus,
      taskId, date, XpEventType.workedOn, XpEventType.taskComplete,
    ]);
  }

  /// Deletes the task-less [eventType] XP event on [date], such as the "all
  /// Today's 5 complete" bonus.
  Future<int> deleteXpEventForDay(String eventType, String date) {
    return _deleteXpEventsAndQueue(
        'task_id IS NULL AND event_type = ? AND date = ?', [eventType, date]);
  }

  /// Deletes the XP events matching [where] and queues a removal for each, so
  /// the push tombstones them in Firestore and other devices drop them too.
  Future<int> _deleteXpEventsAndQueue(String where, List<Object?> args) async {
    final db = await database;
    return db.transaction((txn) async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final rows = await txn.query('xp_events',
          columns: ['sync_id'], where: where, whereArgs: args);
      final deleted = await txn.delete('xp_events', where: where, whereArgs: args);
      for (final row in rows) {
        final syncId = row['sync_id'] as String?;
        if (syncId == null) continue;
        await txn.delete('sync_queue',
            where: "entity_type = 'xp_event' AND action = 'add' AND key1 = ?",
            whereArgs: [syncId]);
        await txn.insert('sync_queue', {
          'entity_type': 'xp_event', 'action': 'remove', 'key1': syncId,
          'key2': '', 'created_at': now,
        });
      }
      return deleted;
    });
  }

  /// Returns total XP earned (all time).
  Future<int> getTotalXp() async {
    final db = await database;
    final result = await db.rawQuery(
      'SELECT COALESCE(SUM(xp_amount), 0) AS total FROM xp_events');
    return (result.first['total'] as int?) ?? 0;
  }

  /// Returns the XP earned on [date] (YYYY-MM-DD).
  Future<int> getXpForDate(String date) async {
    final db = await database;
    final result = await db.rawQuery(
      'SELECT COALESCE(SUM(xp_amount), 0) AS total FROM xp_events WHERE date = ?',
      [date]);
    return (result.first['total'] as int?) ?? 0;
  }

  /// Returns daily task completion counts for the week starting on [mondayDate].
  Future<List<int>> getCompletionsForWeek(String mondayDate) async {
    final monday = DateTime.parse(mondayDate);
    final mondayMs = monday.millisecondsSinceEpoch;
    final nextMondayMs = monday.add(const Duration(days: 7)).millisecondsSinceEpoch;

    final db = await database;
    // Count tasks completed each day
    final completedRows = await db.rawQuery('''
      SELECT DATE(completed_at / 1000, 'unixepoch', 'localtime') AS day, COUNT(*) AS cnt
      FROM tasks
      WHERE completed_at >= ? AND completed_at < ?
      GROUP BY day
    ''', [mondayMs, nextMondayMs]);

    // Count tasks worked-on each day (via last_worked_at, excluding already-counted completions)
    final workedRows = await db.rawQuery('''
      SELECT DATE(last_worked_at / 1000, 'unixepoch', 'localtime') AS day, COUNT(*) AS cnt
      FROM tasks
      WHERE last_worked_at >= ? AND last_worked_at < ?
        AND (completed_at IS NULL OR completed_at < ? OR completed_at >= ?)
      GROUP BY day
    ''', [mondayMs, nextMondayMs, mondayMs, nextMondayMs]);

    final weekCounts = List.filled(7, 0);
    for (final row in completedRows) {
      final day = row['day'] as String?;
      if (day == null) continue;
      final date = DateTime.parse(day);
      final idx = date.weekday - 1;
      if (idx >= 0 && idx < 7) weekCounts[idx] += (row['cnt'] as int?) ?? 0;
    }
    for (final row in workedRows) {
      final day = row['day'] as String?;
      if (day == null) continue;
      final date = DateTime.parse(day);
      final idx = date.weekday - 1;
      if (idx >= 0 && idx < 7) weekCounts[idx] += (row['cnt'] as int?) ?? 0;
    }
    return weekCounts;
  }

  /// Returns daily XP sums for a week (Mon–Sun).
  /// [mondayDate] is the Monday in YYYY-MM-DD format.
  /// Returns a list of 7 ints (index 0 = Monday).
  Future<List<int>> getXpForWeek(String mondayDate) async {
    final monday = DateTime.parse(mondayDate);
    final sunday = monday.add(const Duration(days: 6));
    final sundayDate = _dateKey(sunday);

    final db = await database;
    final rows = await db.rawQuery('''
      SELECT date, SUM(xp_amount) AS total
      FROM xp_events
      WHERE date >= ? AND date <= ?
      GROUP BY date
      ORDER BY date ASC
    ''', [mondayDate, sundayDate]);

    final weekXp = List.filled(7, 0);
    for (final row in rows) {
      final date = DateTime.parse(row['date'] as String);
      final dayIndex = date.weekday - 1; // Monday=0, Sunday=6
      weekXp[dayIndex] = (row['total'] as int?) ?? 0;
    }
    return weekXp;
  }

  /// Returns the latest "Done today" and "Done for good" actions that earned
  /// XP, newest first, at most [limit]. Actions on deleted tasks are left out.
  Future<List<RecentWin>> getRecentWins({required int limit}) async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT t.name, xe.event_type, xe.xp_amount, xe.date
      FROM xp_events xe
      JOIN tasks t ON t.id = xe.task_id
      WHERE xe.event_type IN (?, ?)
      ORDER BY xe.created_at DESC, xe.id DESC
      LIMIT ?
    ''', [XpEventType.workedOn, XpEventType.taskComplete, limit]);
    return [
      for (final row in rows)
        (
          taskName: row['name'] as String,
          finished: row['event_type'] == XpEventType.taskComplete,
          xp: row['xp_amount'] as int,
          date: row['date'] as String,
        ),
    ];
  }

  /// Returns the tasks in progress that earned start XP, newest first, at most
  /// [limit]. Finished, skipped, stopped and deleted tasks are left out.
  Future<List<RecentStart>> getRecentlyStarted({required int limit}) async {
    final db = await database;
    // Two devices that start one task on different days, before they sync,
    // each add a start event for it. GROUP BY lists the task once. With MAX() in
    // the query, SQLite takes xp_amount and date from the row that has the
    // maximum: https://www.sqlite.org/lang_select.html#bareagg
    final rows = await db.rawQuery('''
      SELECT t.name, xe.xp_amount, xe.date, MAX(xe.created_at) AS latest_start
      FROM xp_events xe
      JOIN tasks t ON t.id = xe.task_id
      WHERE xe.event_type = ?
        AND t.started_at IS NOT NULL
        AND t.completed_at IS NULL
        AND t.skipped_at IS NULL
      GROUP BY xe.task_id
      ORDER BY latest_start DESC, xe.id DESC
      LIMIT ?
    ''', [XpEventType.taskStarted, limit]);
    return [
      for (final row in rows)
        (
          taskName: row['name'] as String,
          xp: row['xp_amount'] as int,
          date: row['date'] as String,
        ),
    ];
  }

  /// Returns number of active days in the given week (0–7).
  Future<int> getWeekActiveDays(String mondayDate) async {
    final monday = DateTime.parse(mondayDate);
    final sundayDate = _dateKey(monday.add(const Duration(days: 6)));

    final db = await database;
    final result = await db.rawQuery('''
      SELECT COUNT(DISTINCT date) AS cnt
      FROM xp_events
      WHERE date >= ? AND date <= ?
    ''', [mondayDate, sundayDate]);
    return (result.first['cnt'] as int?) ?? 0;
  }

  /// Returns all XP events that have sync_ids (for Firestore push).
  Future<List<Map<String, dynamic>>> getXpEventsForSync() async {
    final db = await database;
    return db.rawQuery('''
      SELECT xe.*, t.sync_id AS task_sync_id
      FROM xp_events xe
      LEFT JOIN tasks t ON xe.task_id = t.id
      WHERE xe.sync_id IS NOT NULL
    ''');
  }

  /// Upserts an XP event from Firestore (pull). Matches on sync_id.
  /// [taskSyncId] is resolved to the local task, so an undo on this device
  /// can find XP another device awarded.
  ///
  /// An event with a local add or removal still queued for the push is left
  /// alone. Returns true if a row was inserted or changed.
  Future<bool> upsertXpEventFromRemote({
    required String syncId,
    required String eventType,
    required int xpAmount,
    String? taskSyncId,
    required String date,
    required int createdAt,
  }) async {
    final db = await database;
    return db.transaction((txn) async {
      // Bug fix: an undo not pushed yet used to come back here, because the
      // cloud still had the event. The queued change wins until it is pushed.
      final queued = await txn.query('sync_queue',
          columns: ['id'],
          where: "entity_type = 'xp_event' AND key1 = ?",
          whereArgs: [syncId],
          limit: 1);
      if (queued.isNotEmpty) return false;

      final existing = await txn.query('xp_events',
          columns: ['xp_amount', 'created_at'],
          where: 'sync_id = ?',
          whereArgs: [syncId]);
      if (existing.isNotEmpty) {
        // Bug fix: an existing event used to be left as it was. Completing a
        // task again on the same day reuses the sync id but can earn a
        // different amount, so XP totals differed between devices.
        final row = existing.first;
        if (row['xp_amount'] == xpAmount && row['created_at'] == createdAt) {
          return false;
        }
        await txn.update(
            'xp_events', {'xp_amount': xpAmount, 'created_at': createdAt},
            where: 'sync_id = ?', whereArgs: [syncId]);
        return true;
      }

      int? taskId;
      if (taskSyncId != null) {
        final rows = await txn.query('tasks',
            columns: ['id'], where: 'sync_id = ?', whereArgs: [taskSyncId]);
        if (rows.isNotEmpty) taskId = rows.first['id'] as int;
      }
      await txn.insert('xp_events', {
        'event_type': eventType,
        'xp_amount': xpAmount,
        'task_id': taskId,
        'date': date,
        'created_at': createdAt,
        'sync_id': syncId,
      });
      return true;
    });
  }

  /// Deletes all XP events (used by replaceLocalWithCloud).
  Future<void> deleteAllXpEvents() async {
    final db = await database;
    await db.delete('xp_events');
  }

  /// Returns an XP event by sync_id (for individual push from sync queue).
  Future<Map<String, dynamic>?> getXpEventBySyncId(String syncId) async {
    final db = await database;
    final rows = await db.rawQuery('''
      SELECT xe.*, t.sync_id AS task_sync_id
      FROM xp_events xe
      LEFT JOIN tasks t ON xe.task_id = t.id
      WHERE xe.sync_id = ?
    ''', [syncId]);
    if (rows.isEmpty) return null;
    return rows.first;
  }

  /// Returns XP event sync_ids (for reconciliation during pull): all of them,
  /// or only events dated on or after [sinceDate] (YYYY-MM-DD).
  Future<Set<String>> getAllXpEventSyncIds({String? sinceDate}) async {
    final db = await database;
    final rows = sinceDate == null
        ? await db.rawQuery(
            'SELECT sync_id FROM xp_events WHERE sync_id IS NOT NULL')
        : await db.rawQuery(
            'SELECT sync_id FROM xp_events WHERE sync_id IS NOT NULL AND date >= ?',
            [sinceDate]);
    return rows.map((r) => r['sync_id'] as String).toSet();
  }

  /// Deletes an XP event by sync_id (used during pull reconciliation).
  /// Queues nothing: the removal came from the cloud. An event with an add
  /// still queued for the push is kept. Returns true if a row was deleted.
  Future<bool> deleteXpEventBySyncId(String syncId) async {
    final db = await database;
    // Bug fix: the pull used to read the queued adds before asking the cloud,
    // so XP earned during that request was deleted and never pushed. Checking
    // the queue in the DELETE itself leaves no gap.
    final deleted = await db.delete('xp_events',
        where: '''
          sync_id = ? AND NOT EXISTS (
            SELECT 1 FROM sync_queue
            WHERE entity_type = 'xp_event' AND action = 'add'
              AND key1 = xp_events.sync_id
          )
        ''',
        whereArgs: [syncId]);
    return deleted > 0;
  }

  /// Returns YYYY-MM-DD date key from DateTime.
  static String _dateKey(DateTime dt) {
    return '${dt.year.toString().padLeft(4, '0')}-'
        '${dt.month.toString().padLeft(2, '0')}-'
        '${dt.day.toString().padLeft(2, '0')}';
  }
}
