import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:task_roulette/data/character_choice.dart';
import 'package:task_roulette/data/database_helper.dart';
import 'package:task_roulette/data/xp_config.dart';
import 'package:task_roulette/models/task.dart';
import 'package:task_roulette/providers/progression_provider.dart';
import 'package:task_roulette/utils/display_utils.dart' show dateKeyFor;

void main() {
  late DatabaseHelper db;
  late ProgressionProvider provider;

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
    provider = ProgressionProvider();
    await provider.init();
  });

  tearDown(() async {
    await db.reset();
  });

  /// Helper to create a real task and return its ID.
  Future<int> createTask([String name = 'Test task']) async {
    return db.insertTask(Task(name: name));
  }

  group('init', () {
    // Baseline: fresh init has 0 XP
    test('starts with 0 XP and default rank', () {
      expect(provider.totalXp, 0);
      expect(provider.tierIndex, 0);
      expect(provider.recentWins, isEmpty);
    });

    // XP counts from the day the feature launches: tasks completed before
    // the first launch earn nothing.
    test('does not award XP for history from before the first launch',
        () async {
      final taskId = await createTask();
      await db.completeTask(taskId);
      SharedPreferences.setMockInitialValues({});
      final fresh = ProgressionProvider();
      await fresh.init();
      expect(fresh.totalXp, 0);
    });

    // Mechanism: class defaults to adventurer when not chosen
    test('defaults to adventurer class when not chosen', () {
      expect(provider.rankClass, RankClass.adventurer);
      expect(provider.classChosen, isFalse);
    });

    // Mechanism: restores class choice from SharedPreferences
    test('restores class choice from SharedPreferences', () async {
      SharedPreferences.setMockInitialValues({
        'progression_rank_class': RankClass.warrior.index,
      });
      final p2 = ProgressionProvider();
      await p2.init();
      expect(p2.rankClass, RankClass.warrior);
      expect(p2.classChosen, isTrue);
    });
  });

  group('awardXp', () {
    // Baseline: awarding XP increases total
    test('increases total XP', () async {
      final taskId = await createTask();
      await provider.awardXp(XpEventType.taskComplete, 20, taskId: taskId);
      expect(provider.totalXp, 20);
    });

    // Mechanism: multiple awards accumulate
    test('multiple awards accumulate', () async {
      final t1 = await createTask('Task 1');
      final t2 = await createTask('Task 2');
      await provider.awardXp(XpEventType.taskComplete, 20, taskId: t1);
      await provider.awardXp(XpEventType.workedOn, 10, taskId: t2);
      expect(provider.totalXp, 30);
    });

    // Mechanism: rank updates when XP crosses threshold
    test('rank updates when crossing threshold', () async {
      // Award enough XP to reach tier 1 (100 XP) using null taskId (special
      // events). One event: repeats of the same event on one day count once.
      await provider.awardXp(XpEventType.todaysFiveComplete, 100);
      expect(provider.totalXp, 100);
      expect(provider.tierIndex, 1);
    });

    // Mechanism: awarding XP with null taskId works (special events)
    test('works with null taskId for special events', () async {
      await provider.awardXp(XpEventType.todaysFiveComplete, 30);
      expect(provider.totalXp, 30);
    });
  });

  group('setCharacter', () {
    // Baseline: changes class and updates rank title
    test('changes class and persists', () async {
      await provider.setCharacter(RankClass.mage, RankGender.male);
      expect(provider.rankClass, RankClass.mage);
      expect(provider.classChosen, isTrue);
      expect(provider.rankTitle, 'Initiate'); // Mage tier 0
    });

    // Mechanism: class change updates rank title without changing XP
    test('class change updates title but not XP', () async {
      final taskId = await createTask();
      await provider.awardXp(XpEventType.taskComplete, 20, taskId: taskId);
      final xpBefore = provider.totalXp;
      await provider.setCharacter(RankClass.warrior, RankGender.male);
      expect(provider.totalXp, xpBefore);
      expect(provider.rankTitle, 'Apprentice'); // Warrior tier 0
    });

    test('reports a saved character, so that it can be synced', () async {
      CharacterChoice? savedWhenReported;
      final reported = Completer<void>();
      provider.onCharacterSaved = () async {
        savedWhenReported = await CharacterChoice.load();
        reported.complete();
      };

      await provider.setCharacter(RankClass.mage, RankGender.female);
      await reported.future;

      expect(savedWhenReported!.rankClass, RankClass.mage);
      expect(savedWhenReported!.gender, RankGender.female);
    });

    test('a new choice is dated after one from a device with a fast clock',
        () async {
      final future = DateTime.now().add(const Duration(days: 1));
      await CharacterChoice(
        rankClass: RankClass.mage,
        gender: RankGender.male,
        updatedAt: future.millisecondsSinceEpoch,
      ).save();

      await provider.setCharacter(RankClass.warrior, RankGender.male);

      expect((await CharacterChoice.load())!.updatedAt,
          greaterThan(future.millisecondsSinceEpoch));
    });
  });

  test('the character starts male, and a change survives a restart', () async {
    expect(provider.rankGender, RankGender.male);

    await provider.setCharacter(RankClass.adventurer, RankGender.female);
    expect(provider.rankGender, RankGender.female);

    final restarted = ProgressionProvider();
    await restarted.init();
    expect(restarted.rankGender, RankGender.female);
  });

  group('rank celebration', () {
    test('leaving Stats before it loads keeps the new rank eligible', () async {
      await provider.awardXp(XpEventType.todaysFiveComplete, 100);

      expect(await provider.takeUncelebratedTier(isVisible: () => false), isNull);
      expect(await provider.takeUncelebratedTier(isVisible: () => true), 1);
    });

    test('hasNewRank lasts from a rank-up until it is celebrated', () async {
      expect(provider.hasNewRank, isFalse);
      await provider.awardXp(XpEventType.todaysFiveComplete, 100);
      expect(provider.hasNewRank, isTrue);

      // Still uncelebrated after reopening the app.
      final reopened = ProgressionProvider();
      addTearDown(reopened.dispose);
      await reopened.init();
      expect(reopened.hasNewRank, isTrue);

      var notified = false;
      reopened.addListener(() => notified = true);
      await reopened.takeUncelebratedTier(isVisible: () => true);
      expect(reopened.hasNewRank, isFalse);
      expect(notified, isTrue);
    });

    test('remembers a celebrated tier after reopening the app', () async {
      await provider.awardXp(XpEventType.todaysFiveComplete, 100);
      expect(await provider.takeUncelebratedTier(isVisible: () => true), 1);

      final reopened = ProgressionProvider();
      addTearDown(reopened.dispose);
      await reopened.init();
      expect(await reopened.takeUncelebratedTier(isVisible: () => true), isNull);

      final taskId = await createTask();
      await reopened.awardXp(XpEventType.taskComplete, 200, taskId: taskId);
      expect(await reopened.takeUncelebratedTier(isVisible: () => true), 2);
    });
  });

  group('rankProgress', () {
    // Baseline: 0 XP = 0 progress
    test('returns 0 at start', () {
      expect(provider.rankProgress, 0.0);
    });

    // Mechanism: mid-tier progress
    test('returns fractional progress mid-tier', () async {
      // Use null taskId (special event) to avoid FK constraint
      await provider.awardXp(XpEventType.todaysFiveComplete, 50);
      // Tier 0 is 0–99 (range 100), so 50 XP = 0.5
      expect(provider.rankProgress, closeTo(0.5, 0.01));
    });
  });

  group('weekly stats', () {
    // Baseline: fresh provider has zero weekly data
    test('starts with zero weekly data', () {
      expect(provider.weeks, hasLength(1));
      expect(provider.weeks.single.dailyXp, List.filled(7, 0));
      expect(provider.weeks.single.activeDays, 0);
    });

    test('lists every week since the first XP, newest first', () async {
      final now = DateTime.now();
      final monday = DateTime(now.year, now.month, now.day - now.weekday + 1);
      DateTime day(int offset) =>
          DateTime(monday.year, monday.month, monday.day + offset);
      // The Sunday of last week, and the Monday and Wednesday of the week
      // three weeks ago.
      for (final (offset, xp) in [(-1, 10), (-21, 20), (-19, 5)]) {
        await db.insertXpEvent(
          eventType: XpEventType.workedOn,
          xpAmount: xp,
          date: dateKeyFor(day(offset)),
        );
      }
      await provider.refresh();

      expect(provider.weeks.map((w) => w.monday),
          [day(0), day(-7), day(-14), day(-21)]);
      expect(provider.weeks.map((w) => w.dailyXp), [
        List.filled(7, 0),
        [0, 0, 0, 0, 0, 0, 10],
        List.filled(7, 0),
        [20, 0, 5, 0, 0, 0, 0],
      ]);
      expect(provider.weeks.map((w) => w.activeDays), [0, 1, 0, 2]);
    });
  });
}
