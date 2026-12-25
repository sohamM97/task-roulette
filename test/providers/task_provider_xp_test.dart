import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:task_roulette/data/database_helper.dart';
import 'package:task_roulette/data/xp_config.dart';
import 'package:task_roulette/models/task.dart';
import 'package:task_roulette/providers/task_provider.dart';
import 'package:task_roulette/utils/display_utils.dart' show todayDateKey;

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

  // Bug: XpAmounts held a streak bonus, but nothing ever awarded it.
  // The bonus is 1 XP per day of the streak, from day 2, capped at 30.
  group('streak bonus', () {
    /// Date key [daysAgo] days before today, in the same format as
    /// todayDateKey().
    String dayKey(int daysAgo) {
      final d = DateTime.now().subtract(Duration(days: daysAgo));
      return '${d.year}-${d.month.toString().padLeft(2, '0')}-'
          '${d.day.toString().padLeft(2, '0')}';
    }

    /// Records XP on each of the [days] days before today, as if the user
    /// had been active on them.
    Future<void> activeOnPastDays(int days) async {
      for (var i = 1; i <= days; i++) {
        await db.insertXpEvent(
            eventType: XpEventType.workedOn, xpAmount: 10, date: dayKey(i));
      }
    }

    Future<int> xpToday() async => (await db.getXpForDate(todayDateKey()));

    test('no bonus on a day with no XP the day before', () async {
      final id = await leaf();
      await provider.markWorkedOn(id);
      expect(await xpToday(), XpAmounts.workedOn);
    });

    test('the second day of a streak earns 2 XP', () async {
      await activeOnPastDays(1);
      final id = await leaf();
      await provider.markWorkedOn(id);
      expect(await xpToday(), XpAmounts.workedOn + 2);
    });

    test('the third day of a streak earns 3 XP', () async {
      await activeOnPastDays(2);
      final id = await leaf();
      await provider.markWorkedOn(id);
      expect(await xpToday(), XpAmounts.workedOn + 3);
    });

    test('the bonus stops growing at 30', () async {
      await activeOnPastDays(39);
      final id = await leaf();
      await provider.markWorkedOn(id);
      expect(await xpToday(), XpAmounts.workedOn + 30);
    });

    test('a second action on the same day adds no second bonus', () async {
      await activeOnPastDays(1);
      final a = await leaf();
      final b = await leaf();
      await provider.markWorkedOn(a);
      await provider.markWorkedOn(b);
      expect(await xpToday(), 2 * XpAmounts.workedOn + 2);
    });

    test('undoing the day\'s only action takes the bonus back too', () async {
      // Otherwise "Done today" then undo would earn the bonus for nothing.
      await activeOnPastDays(1);
      final id = await leaf();
      await provider.markWorkedOn(id);
      await provider.unmarkWorkedOn(id);
      expect(await xpToday(), 0);
    });

    test('undoing one of two actions keeps the bonus', () async {
      await activeOnPastDays(1);
      final a = await leaf();
      final b = await leaf();
      await provider.markWorkedOn(a);
      await provider.markWorkedOn(b);
      await provider.unmarkWorkedOn(a);
      expect(await xpToday(), XpAmounts.workedOn + 2);
    });
  });
}
