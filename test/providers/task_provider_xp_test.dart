import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:task_roulette/data/database_helper.dart';
import 'package:task_roulette/data/xp_config.dart';
import 'package:task_roulette/models/task.dart';
import 'package:task_roulette/providers/task_provider.dart';
import 'package:task_roulette/utils/display_utils.dart'
    show dateKeyFor, todayDateKey;

/// XP is awarded and revoked by [TaskProvider], so every screen that starts,
/// works on or completes a task (Starred, All Tasks, Today's 5, the archive)
/// earns the same XP.
void main() {
  // saveTodaysFiveState stamps the LWW timestamp in SharedPreferences.
  TestWidgetsFlutterBinding.ensureInitialized();

  late DatabaseHelper db;
  late TaskProvider provider;
  late int xpChangedCalls;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    DatabaseHelper.testDatabasePath = inMemoryDatabasePath;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = DatabaseHelper();
    await db.reset();
    await db.database;
    xpChangedCalls = 0;
    provider = TaskProvider()..onXpChanged = () => xpChangedCalls++;
  });

  tearDown(() async {
    await db.reset();
  });

  Future<int> leaf({int priority = 0}) async {
    final id = await db.insertTask(Task(name: 'Leaf', priority: priority));
    await provider.loadRootTasks();
    return id;
  }

  Future<void> putInTodaysFive(int taskId) => db.saveTodaysFiveState(
        date: todayDateKey(),
        taskIds: [taskId],
        completedIds: const {},
        workedOnIds: const {},
        pinnedIds: {taskId},
      );

  group('awarding', () {
    test('"Done today" from any screen awards worked-on XP', () async {
      // Bug: markWorkedOn awarded nothing, so "Done today" from Starred or
      // All Tasks earned no XP.
      final id = await leaf();
      await provider.markWorkedOn(id);
      expect(await db.getTotalXp(), XpAmounts.workedOn);
      expect(xpChangedCalls, 1);
    });

    test('"Done today" that navigates back awards worked-on XP', () async {
      final id = await leaf();
      await provider.markWorkedOnAndNavigateBack(id, alsoStart: true);
      // The automatic start that comes with "Done today" earns nothing.
      expect(await db.getTotalXp(), XpAmounts.workedOn);
    });

    test('completing without navigating awards completion XP', () async {
      // Bug: completeTaskOnly (used by the Starred dialog and Today's 5)
      // awarded nothing.
      final id = await leaf();
      await provider.completeTaskOnly(id);
      expect(await db.getTotalXp(), XpAmounts.taskComplete);
    });

    test('completing and navigating back awards completion XP', () async {
      final id = await leaf();
      await provider.completeTask(id);
      expect(await db.getTotalXp(), XpAmounts.taskComplete);
    });

    test('starting a task awards start XP', () async {
      final id = await leaf();
      await provider.startTask(id);
      expect(await db.getTotalXp(), XpAmounts.taskStarted);
    });

    test('a start with awardXp: false earns nothing', () async {
      final id = await leaf();
      await provider.startTask(id, awardXp: false);
      expect(await db.getTotalXp(), 0);
    });

    test('a task in Today\'s 5 gets the bonus whichever screen marks it',
        () async {
      final id = await leaf();
      await putInTodaysFive(id);
      await provider.markWorkedOn(id);
      expect(await db.getTotalXp(),
          XpAmounts.workedOn + XpAmounts.todaysFiveBonus);
    });

    test('a high-priority task gets the priority bonus', () async {
      final id = await leaf(priority: 1);
      await provider.completeTaskOnly(id);
      expect(await db.getTotalXp(),
          XpAmounts.taskComplete + XpAmounts.highPriorityBonus);
    });

    test('"Done today" then "Done for good" on one day earns both bonuses',
        () async {
      // Each action is one XP event with its bonuses included, so the two
      // actions do not share a single Today's 5 bonus.
      final id = await leaf();
      await putInTodaysFive(id);
      await provider.markWorkedOn(id);
      await provider.completeTaskOnly(id);
      expect(
          await db.getTotalXp(),
          XpAmounts.workedOn +
              XpAmounts.taskComplete +
              2 * XpAmounts.todaysFiveBonus);
    });
  });

  group('revoking', () {
    test('undoing "Done today" takes back only its XP', () async {
      // Bug: unmarkWorkedOn revoked nothing outside Today's 5.
      final id = await leaf();
      await putInTodaysFive(id);
      await provider.completeTaskOnly(id);
      await provider.markWorkedOn(id);
      await provider.unmarkWorkedOn(id);
      expect(await db.getTotalXp(),
          XpAmounts.taskComplete + XpAmounts.todaysFiveBonus);
    });

    test('restoring a completed task takes back its completion XP', () async {
      // Bug: uncompleteTask (undo snackbar, archive restore) revoked nothing.
      final id = await leaf();
      await provider.completeTaskOnly(id);
      await provider.uncompleteTask(id);
      expect(await db.getTotalXp(), 0);
    });

    test('restoring a task completed on an earlier day takes back its XP',
        () async {
      // A task completes once, so re-completing it after a restore must not
      // count twice.
      final id = await leaf();
      await db.insertXpEvent(
        eventType: XpEventType.taskComplete,
        xpAmount: XpAmounts.taskComplete,
        taskId: id,
        date: '2026-01-01',
      );
      await provider.uncompleteTask(id);
      expect(await db.getTotalXp(), 0);
    });

    test('stopping a task started today takes back its start XP', () async {
      final id = await leaf();
      await provider.startTask(id);
      await provider.unstartTask(id);
      expect(await db.getTotalXp(), 0);
    });

    test('stopping a task revokes XP from its original start date', () async {
      final id = await db.insertTask(Task(
        name: 'Earlier start',
        startedAt: DateTime(2026, 1, 1, 12).millisecondsSinceEpoch,
      ));
      await db.insertXpEvent(
        eventType: XpEventType.taskStarted,
        xpAmount: XpAmounts.taskStarted,
        taskId: id,
        date: '2026-01-01',
      );
      await provider.unstartTask(id);
      expect(await db.getTotalXp(), 0);
    });
  });

  // Bug: only the Today tab awarded and revoked this bonus, so finishing the
  // fifth task from All Tasks earned nothing, and undoing a task there kept
  // the 30 XP.
  group('all Today\'s 5 complete bonus', () {
    /// Creates [count] tasks and puts them in today's Today's 5.
    Future<List<int>> fillTodaysFive({int count = 5}) async {
      final ids = [for (var i = 0; i < count; i++) await leaf()];
      await db.saveTodaysFiveState(
        date: todayDateKey(),
        taskIds: ids,
        completedIds: const {},
        workedOnIds: const {},
        pinnedIds: ids.toSet(),
      );
      return ids;
    }

    Future<int> bonusXp() async {
      final rows = await (await db.database).query('xp_events',
          where: 'event_type = ?',
          whereArgs: [XpEventType.todaysFiveComplete]);
      return rows.fold<int>(0, (sum, row) => sum + (row['xp_amount'] as int));
    }

    test('finishing the fifth task awards it once', () async {
      final ids = await fillTodaysFive();
      for (final id in ids.take(4)) {
        await provider.markWorkedOn(id);
      }
      expect(await bonusXp(), 0);
      await provider.completeTask(ids.last);
      expect(await bonusXp(), XpAmounts.allTodaysFiveComplete);
      // A second action on a finished task adds no second bonus.
      await provider.completeTaskOnly(ids.first);
      expect(await bonusXp(), XpAmounts.allTodaysFiveComplete);
    });

    test('"Done today" that navigates back awards it too', () async {
      final ids = await fillTodaysFive();
      for (final id in ids) {
        await provider.markWorkedOnAndNavigateBack(id, alsoStart: true);
      }
      expect(await bonusXp(), XpAmounts.allTodaysFiveComplete);
    });

    test('undoing a task takes it back, and redoing the task restores it',
        () async {
      final ids = await fillTodaysFive();
      for (final id in ids) {
        await provider.completeTaskOnly(id);
      }
      await provider.uncompleteTask(ids.last);
      expect(await bonusXp(), 0);
      await provider.completeTaskOnly(ids.last);
      expect(await bonusXp(), XpAmounts.allTodaysFiveComplete);
      await provider.uncompleteTask(ids.last);
      await provider.markWorkedOn(ids.last);
      await provider.unmarkWorkedOn(ids.last);
      expect(await bonusXp(), 0);
    });

    test('undoing a task outside Today\'s 5 keeps it', () async {
      final ids = await fillTodaysFive();
      final other = await leaf();
      await provider.completeTaskOnly(other);
      for (final id in ids) {
        await provider.completeTaskOnly(id);
      }
      await provider.uncompleteTask(other);
      expect(await bonusXp(), XpAmounts.allTodaysFiveComplete);
    });

    test('finishing fewer than five tasks earns nothing', () async {
      final ids = await fillTodaysFive(count: 4);
      for (final id in ids) {
        await provider.completeTaskOnly(id);
      }
      expect(await bonusXp(), 0);
    });
  });

  group('recently started list', () {
    Future<List<String>> listed() async => [
          for (final start in await db.getRecentlyStarted(limit: 20))
            start.taskName,
        ];

    test('follows a task through start, finish, restore and stop', () async {
      final id = await leaf();

      await provider.startTask(id);
      expect(await listed(), ['Leaf']);

      await provider.completeTaskOnly(id);
      expect(await listed(), isEmpty);

      // Restoring the task keeps it in progress, with its start XP.
      await provider.uncompleteTask(id);
      expect(await listed(), ['Leaf']);

      await provider.unstartTask(id);
      expect(await listed(), isEmpty);
    });

    test('keeps a started task after "Done today" and its undo', () async {
      final id = await leaf();
      await provider.startTask(id);

      await provider.markWorkedOn(id);
      expect(await listed(), ['Leaf']);

      await provider.unmarkWorkedOn(id);
      expect(await listed(), ['Leaf']);
    });

    test('leaves out the automatic start of "Done today"', () async {
      final id = await leaf();

      await provider.markWorkedOnAndNavigateBack(id, alsoStart: true);

      expect((await db.getTaskById(id))!.isStarted, isTrue);
      expect(await listed(), isEmpty);
    });
  });

  test('XP on the day before does not change what a task earns', () async {
    // There is no streak bonus: a missed day must not cost any XP.
    final yesterday = DateTime.now().subtract(const Duration(days: 1));
    await db.insertXpEvent(
        eventType: XpEventType.workedOn,
        xpAmount: 10,
        date: dateKeyFor(yesterday));
    final id = await leaf();
    await provider.markWorkedOn(id);
    expect(await db.getXpForDate(todayDateKey()), XpAmounts.workedOn);
  });
}
