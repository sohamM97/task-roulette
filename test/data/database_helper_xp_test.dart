import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:task_roulette/data/database_helper.dart';
import 'package:task_roulette/data/xp_config.dart';
import 'package:task_roulette/models/task.dart';

void main() {
  late DatabaseHelper db;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    DatabaseHelper.testDatabasePath = inMemoryDatabasePath;
  });

  setUp(() async {
    db = DatabaseHelper();
    await db.reset();
    await db.database;
  });

  tearDown(() async {
    await db.reset();
  });

  group('insertXpEvent', () {
    // Baseline: insert and retrieve XP event
    test('inserts an XP event and increases total XP', () async {
      await db.insertXpEvent(
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        date: '2026-04-01',
      );
      final total = await db.getTotalXp();
      expect(total, 20);
    });

    // Mechanism: multiple events accumulate
    test('multiple events accumulate XP', () async {
      await db.insertXpEvent(
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        date: '2026-04-01',
      );
      await db.insertXpEvent(
        eventType: XpEventType.workedOn,
        xpAmount: 10,
        date: '2026-04-01',
      );
      final total = await db.getTotalXp();
      expect(total, 30);
    });

    // Baseline: event with task_id links correctly
    test('inserts event with task_id', () async {
      final taskId = await db.insertTask(Task(name: 'Test task'));
      final rowId = await db.insertXpEvent(
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        taskId: taskId,
        date: '2026-04-01',
      );
      expect(rowId, greaterThan(0));
      final total = await db.getTotalXp();
      expect(total, 20);
    });
  });

  group('getTotalXp', () {
    // Edge case: empty table returns 0
    test('returns 0 when no events exist', () async {
      final total = await db.getTotalXp();
      expect(total, 0);
    });
  });

  group('deleteXpEventsForTask', () {
    // Mechanism: deletes matching events and reduces total
    test('deletes events for specific task, type, and date', () async {
      final taskId = await db.insertTask(Task(name: 'Test'));
      await db.insertXpEvent(
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        taskId: taskId,
        date: '2026-04-01',
      );
      await db.insertXpEvent(
        eventType: XpEventType.workedOn,
        xpAmount: 10,
        taskId: taskId,
        date: '2026-04-01',
      );
      // Delete only task_complete events
      final deleted = await db.deleteXpEventsForTask(
        taskId, XpEventType.taskComplete, '2026-04-01',
      );
      expect(deleted, 1);
      final total = await db.getTotalXp();
      expect(total, 10); // only workedOn remains
    });

    // Edge case: no matching events — returns 0
    test('returns 0 when no matching events', () async {
      final deleted = await db.deleteXpEventsForTask(
        999, XpEventType.taskComplete, '2026-04-01',
      );
      expect(deleted, 0);
    });

    // Mechanism: only deletes for matching date
    test('does not delete events on different dates', () async {
      final taskId = await db.insertTask(Task(name: 'Test'));
      await db.insertXpEvent(
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        taskId: taskId,
        date: '2026-04-01',
      );
      await db.insertXpEvent(
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        taskId: taskId,
        date: '2026-04-02',
      );
      await db.deleteXpEventsForTask(
        taskId, XpEventType.taskComplete, '2026-04-01',
      );
      final total = await db.getTotalXp();
      expect(total, 20); // only April 2 remains
    });

    // Mechanism: a null date deletes the event from every date
    test('deletes events on every date when date is null', () async {
      final taskId = await db.insertTask(Task(name: 'Test'));
      for (final date in ['2026-04-01', '2026-04-02']) {
        await db.insertXpEvent(
          eventType: XpEventType.taskComplete,
          xpAmount: 20,
          taskId: taskId,
          date: date,
        );
      }
      final deleted =
          await db.deleteXpEventsForTask(taskId, XpEventType.taskComplete, null);
      expect(deleted, 2);
    });
  });

  group('deleteXpEventForDay', () {
    // Mechanism: deletes only the task-less event on that date
    test('deletes the task-less event and keeps task events', () async {
      final taskId = await db.insertTask(Task(name: 'Test'));
      await db.insertXpEvent(
        eventType: XpEventType.todaysFiveComplete,
        xpAmount: 30,
        date: '2026-04-01',
      );
      await db.insertXpEvent(
        eventType: XpEventType.workedOn,
        xpAmount: 10,
        taskId: taskId,
        date: '2026-04-01',
      );
      final deleted = await db.deleteXpEventForDay(
          XpEventType.todaysFiveComplete, '2026-04-01');
      expect(deleted, 1);
      expect(await db.getTotalXp(), 10);
    });
  });

  group('getXpForWeek', () {
    // Baseline: returns 7-element list of daily XP sums
    test('returns XP sums for each day of the week', () async {
      // 2026-03-30 is Monday
      await db.insertXpEvent(
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        date: '2026-03-30', // Monday
      );
      await db.insertXpEvent(
        eventType: XpEventType.workedOn,
        xpAmount: 10,
        date: '2026-03-30', // Monday again
      );
      await db.insertXpEvent(
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        date: '2026-04-02', // Thursday
      );
      final week = await db.getXpForWeek('2026-03-30');
      expect(week.length, 7);
      expect(week[0], 30); // Monday: 20+10
      expect(week[3], 20); // Thursday
      expect(week[1], 0); // Tuesday: nothing
    });

    // Edge case: empty week returns all zeros
    test('returns all zeros for week with no events', () async {
      final week = await db.getXpForWeek('2026-03-30');
      expect(week, List.filled(7, 0));
    });

    // Edge case: events outside the week are excluded
    test('excludes events outside the week range', () async {
      await db.insertXpEvent(
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        date: '2026-03-29', // Sunday before the week
      );
      await db.insertXpEvent(
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        date: '2026-04-06', // Monday of next week
      );
      final week = await db.getXpForWeek('2026-03-30');
      expect(week, List.filled(7, 0));
    });
  });

  group('getRecentWins', () {
    Future<int> win(String name, String eventType, int xp, String date) async {
      final taskId = await db.insertTask(Task(name: name));
      await db.insertXpEvent(
          eventType: eventType, xpAmount: xp, taskId: taskId, date: date);
      return taskId;
    }

    test('lists "Done today" and "Done for good" tasks, newest first',
        () async {
      await win('Report', XpEventType.workedOn, 10, '2026-01-05');
      await win('Taxes', XpEventType.taskComplete, 20, '2026-01-06');

      final wins = await db.getRecentWins(limit: 5);
      expect(wins, [
        (taskName: 'Taxes', finished: true, xp: 20, date: '2026-01-06'),
        (taskName: 'Report', finished: false, xp: 10, date: '2026-01-05'),
      ]);
    });

    // Edge case: these events are not a task the user finished or worked on
    test('leaves out started tasks, bonuses and deleted tasks', () async {
      await win('Only started', XpEventType.taskStarted, 5, '2026-01-05');
      await db.insertXpEvent(
          eventType: XpEventType.todaysFiveComplete,
          xpAmount: 30,
          date: '2026-01-05');
      final deleted =
          await win('Deleted', XpEventType.workedOn, 10, '2026-01-05');
      await db.deleteTaskWithRelationships(deleted);

      expect(await db.getRecentWins(limit: 5), isEmpty);
    });

    test('returns at most the limit', () async {
      for (var i = 1; i <= 4; i++) {
        await win('Task $i', XpEventType.workedOn, 10, '2026-01-0$i');
      }
      final wins = await db.getRecentWins(limit: 3);
      expect(wins.map((w) => w.taskName), ['Task 4', 'Task 3', 'Task 2']);
    });
  });

  group('getRecentlyStarted', () {
    Future<int> start(String name, String date) async {
      final taskId = await db.insertTask(Task(name: name));
      await db.startTask(taskId);
      await db.insertXpEvent(
          eventType: XpEventType.taskStarted,
          xpAmount: 5,
          taskId: taskId,
          date: date);
      return taskId;
    }

    test('lists in-progress tasks that earned start XP, newest first',
        () async {
      await start('Report', '2026-01-05');
      await start('Taxes', '2026-01-06');

      expect(await db.getRecentlyStarted(limit: 5), [
        (taskName: 'Taxes', xp: 5, date: '2026-01-06'),
        (taskName: 'Report', xp: 5, date: '2026-01-05'),
      ]);
    });

    test('leaves out tasks that are finished, skipped, stopped or deleted',
        () async {
      await db.completeTask(await start('Finished', '2026-01-05'));
      await db.skipTask(await start('Skipped', '2026-01-05'));
      await db.unstartTask(await start('Stopped', '2026-01-05'));
      await db.deleteTaskWithRelationships(await start('Deleted', '2026-01-05'));

      expect(await db.getRecentlyStarted(limit: 5), isEmpty);
    });

    // Two devices that start one task on different days, before they sync,
    // each add a start event for it.
    test('lists a task with two start events once, by the latest', () async {
      final report = await start('Report', '2026-01-05');
      await start('Taxes', '2026-01-05');
      // Dates these two events before the next one, which could otherwise get
      // the same created_at millisecond.
      await (await db.database)
          .rawUpdate('UPDATE xp_events SET created_at = id');
      await db.insertXpEvent(
          eventType: XpEventType.taskStarted,
          xpAmount: 10,
          taskId: report,
          date: '2026-01-06');

      expect(await db.getRecentlyStarted(limit: 5), [
        (taskName: 'Report', xp: 10, date: '2026-01-06'),
        (taskName: 'Taxes', xp: 5, date: '2026-01-05'),
      ]);
    });

    test('leaves out a task that "Done today" started without start XP',
        () async {
      final taskId = await db.insertTask(Task(name: 'Worked on'));
      await db.startTask(taskId);
      await db.insertXpEvent(
          eventType: XpEventType.workedOn,
          xpAmount: 10,
          taskId: taskId,
          date: '2026-01-05');

      expect(await db.getRecentlyStarted(limit: 5), isEmpty);
    });

    test('returns at most the limit', () async {
      for (var i = 1; i <= 4; i++) {
        await start('Task $i', '2026-01-0$i');
      }
      final started = await db.getRecentlyStarted(limit: 3);
      expect(started.map((s) => s.taskName), ['Task 4', 'Task 3', 'Task 2']);
    });
  });

  group('getWeekActiveDays', () {
    // Baseline: counts distinct active days in a week
    test('counts distinct active days', () async {
      await db.insertXpEvent(
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        date: '2026-03-30', // Monday
      );
      await db.insertXpEvent(
        eventType: XpEventType.workedOn,
        xpAmount: 10,
        date: '2026-03-30', // Monday (duplicate day)
      );
      await db.insertXpEvent(
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        date: '2026-04-01', // Wednesday
      );
      final count = await db.getWeekActiveDays('2026-03-30');
      expect(count, 2); // Monday and Wednesday
    });

    // Edge case: no events = 0
    test('returns 0 for week with no events', () async {
      final count = await db.getWeekActiveDays('2026-03-30');
      expect(count, 0);
    });
  });

  group('deleteAllXpEvents', () {
    // Mechanism: clears all XP events
    test('removes all XP events', () async {
      await db.insertXpEvent(
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        date: '2026-04-01',
      );
      await db.insertXpEvent(
        eventType: XpEventType.workedOn,
        xpAmount: 10,
        date: '2026-04-01',
      );
      await db.deleteAllXpEvents();
      final total = await db.getTotalXp();
      expect(total, 0);
    });
  });

  group('upsertXpEventFromRemote', () {
    // Baseline: inserts new event from remote
    test('inserts event when sync_id does not exist', () async {
      await db.upsertXpEventFromRemote(
        syncId: 'remote-1',
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        date: '2026-04-01',
        createdAt: 1000,
      );
      final total = await db.getTotalXp();
      expect(total, 20);
    });

    // Mechanism: does not duplicate on re-insert (idempotent)
    test('does not duplicate when sync_id already exists', () async {
      await db.upsertXpEventFromRemote(
        syncId: 'remote-1',
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        date: '2026-04-01',
        createdAt: 1000,
      );
      await db.upsertXpEventFromRemote(
        syncId: 'remote-1',
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        date: '2026-04-01',
        createdAt: 2000,
      );
      final total = await db.getTotalXp();
      expect(total, 20); // Not 40
    });

    test('takes the new amount of an event redone on another device', () async {
      // Bug: an event that already existed here was never updated, so the two
      // devices kept different XP totals.
      Future<bool> pullAmount(int xpAmount, int createdAt) =>
          db.upsertXpEventFromRemote(
            syncId: 'redone',
            eventType: XpEventType.taskComplete,
            xpAmount: xpAmount,
            date: '2026-04-01',
            createdAt: createdAt,
          );
      await pullAmount(15, 1000);

      expect(await pullAmount(20, 2000), isTrue);

      expect(await db.getTotalXp(), 20);
      expect(await pullAmount(20, 2000), isFalse, reason: 'nothing changed');
    });

    test('keeps a local event whose push is still queued', () async {
      await db.insertXpEvent(
          eventType: XpEventType.todaysFiveComplete,
          xpAmount: 30,
          date: '2026-04-01');
      final syncId = (await db.getAllXpEventSyncIds()).single;

      final changed = await db.upsertXpEventFromRemote(
        syncId: syncId,
        eventType: XpEventType.todaysFiveComplete,
        xpAmount: 5,
        date: '2026-04-01',
        createdAt: 1000,
      );

      expect(changed, isFalse);
      expect(await db.getTotalXp(), 30);
    });
  });

  group('getXpEventBySyncId', () {
    // Baseline: retrieves event by sync_id
    test('returns event when sync_id matches', () async {
      await db.upsertXpEventFromRemote(
        syncId: 'find-me',
        eventType: XpEventType.workedOn,
        xpAmount: 10,
        date: '2026-04-01',
        createdAt: 1000,
      );
      final event = await db.getXpEventBySyncId('find-me');
      expect(event, isNotNull);
      expect(event!['event_type'], XpEventType.workedOn);
      expect(event['xp_amount'], 10);
    });

    // Edge case: returns null for non-existent sync_id
    test('returns null for unknown sync_id', () async {
      final event = await db.getXpEventBySyncId('nonexistent');
      expect(event, isNull);
    });
  });

  group('getAllXpEventSyncIds', () {
    // Baseline: returns all sync_ids
    test('returns set of all sync_ids', () async {
      await db.upsertXpEventFromRemote(
        syncId: 'id-1',
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        date: '2026-04-01',
        createdAt: 1000,
      );
      await db.upsertXpEventFromRemote(
        syncId: 'id-2',
        eventType: XpEventType.workedOn,
        xpAmount: 10,
        date: '2026-04-01',
        createdAt: 1000,
      );
      final ids = await db.getAllXpEventSyncIds();
      expect(ids, {'id-1', 'id-2'});
    });

    // Edge case: empty table returns empty set
    test('returns empty set when no events', () async {
      final ids = await db.getAllXpEventSyncIds();
      expect(ids, isEmpty);
    });
  });

  group('deleteXpEventBySyncId', () {
    // Mechanism: deletes specific event by sync_id
    test('deletes event by sync_id', () async {
      await db.upsertXpEventFromRemote(
        syncId: 'del-me',
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        date: '2026-04-01',
        createdAt: 1000,
      );
      await db.deleteXpEventBySyncId('del-me');
      final total = await db.getTotalXp();
      expect(total, 0);
    });
  });

  group('one event per action per day', () {
    // Two devices that award the same action on the same day write the same
    // sync id, so syncing both keeps one event.
    test('the same action on the same day gets the same sync id', () async {
      final taskId = await db.insertTask(Task(name: 'Done', syncId: 'done-1'));
      await db.insertXpEvent(
          eventType: XpEventType.taskComplete,
          xpAmount: 20,
          taskId: taskId,
          date: '2026-10-07');
      final first = await db.getAllXpEventSyncIds();
      await db.deleteAllXpEvents();
      await db.insertXpEvent(
          eventType: XpEventType.taskComplete,
          xpAmount: 20,
          taskId: taskId,
          date: '2026-10-07');
      expect(await db.getAllXpEventSyncIds(), first);
    });

    // Regression: the "all Today's 5 complete" bonus was inserted again every
    // time a task was marked done once all five were done.
    test('awarding the all-complete bonus twice on one day counts once',
        () async {
      for (var i = 0; i < 2; i++) {
        await db.insertXpEvent(
          eventType: XpEventType.todaysFiveComplete,
          xpAmount: XpAmounts.allTodaysFiveComplete,
          date: '2026-10-07',
        );
      }
      expect(await db.getTotalXp(), XpAmounts.allTodaysFiveComplete);
    });
  });

  group('XP event foreign key behavior', () {
    // Mechanism: task deletion sets task_id to NULL (ON DELETE SET NULL)
    test('task deletion sets xp event task_id to NULL', () async {
      final taskId = await db.insertTask(Task(name: 'Delete me'));
      await db.insertXpEvent(
        eventType: XpEventType.taskComplete,
        xpAmount: 20,
        taskId: taskId,
        date: '2026-04-01',
      );
      // Delete the task
      await db.deleteTaskWithRelationships(taskId);
      // XP should still be counted
      final total = await db.getTotalXp();
      expect(total, 20);
    });

    // Bug: undoing a deletion restored the task without its XP events, so it
    // was missing from the recent wins and its XP could not be undone.
    Future<int> insertTaskWithWin(String name, String? syncId) async {
      final taskId = await db.insertTask(Task(name: name, syncId: syncId));
      await db.insertXpEvent(
          eventType: XpEventType.workedOn,
          xpAmount: 10,
          taskId: taskId,
          date: '2026-04-01');
      return taskId;
    }

    Future<List<String>> winNames() async => [
          for (final win in await db.getRecentWins(limit: 10)) win.taskName,
        ];

    for (final syncId in ['t1', null]) {
      test('undoing a deletion restores the XP link (sync id: $syncId)',
          () async {
        final taskId = await insertTaskWithWin('Restored', syncId);
        final otherId = await insertTaskWithWin('Still deleted', 't2');
        await db.deleteTaskWithRelationships(otherId);
        final task = (await db.getAllTasks()).single;
        await db.deleteTaskWithRelationships(taskId);
        expect(await winNames(), isEmpty);

        await db.restoreTask(task, [], []);

        expect(await winNames(), ['Restored']);
        expect(
            await db.deleteXpEventsForTask(
                taskId, XpEventType.workedOn, '2026-04-01'),
            1);
        expect(await db.getTotalXp(), 10); // the task that stays deleted
      });
    }

    test('undoing the deletion of a subtree restores every XP link', () async {
      final parentId = await insertTaskWithWin('Parent', 'p');
      final childId = await insertTaskWithWin('Child', 'c');
      await db.addRelationship(parentId, childId);
      final tasks = await db.getAllTasks();
      await db.deleteTaskSubtree(parentId);
      expect(await winNames(), isEmpty);

      await db.restoreTaskSubtree(
        tasks: tasks,
        relationships: [(parentId: parentId, childId: childId)],
        dependencies: [],
      );

      expect(await winNames(), unorderedEquals(['Parent', 'Child']));
    });
  });
}