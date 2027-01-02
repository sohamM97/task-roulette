import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:task_roulette/data/database_helper.dart';
import 'package:task_roulette/data/xp_config.dart';
import 'package:task_roulette/models/task.dart';
import 'package:task_roulette/providers/progression_provider.dart';
import 'package:task_roulette/providers/theme_provider.dart';
import 'package:task_roulette/screens/stats_screen.dart';
import 'package:task_roulette/utils/display_utils.dart'
    show dateKeyFor, todayDateKey;
import '../helpers/async_pump.dart';

void main() {
  late DatabaseHelper db;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    DatabaseHelper.testDatabasePath = inMemoryDatabasePath;
  });

  setUp(() async {
    db = DatabaseHelper();
    await db.reset();
    await db.database;
    // A chosen class keeps the class picker from opening over the screen.
    SharedPreferences.setMockInitialValues({
      'progression_rank_class': RankClass.adventurer.index,
    });
  });

  tearDown(() async {
    await db.reset();
  });

  Future<void> pumpStats(WidgetTester tester) async {
    final progression = ProgressionProvider();
    await tester.runAsync(progression.init);
    await pumpAndLoad(
      tester,
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: progression),
          ChangeNotifierProvider(create: (_) => ThemeProvider()),
        ],
        child: const MaterialApp(home: StatsScreen()),
      ),
    );
  }

  /// Makes the window tall enough to build the whole list, down to its last
  /// card.
  Future<void> useTallWindow(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
  }

  group('This Week chart', () {
    // Bug: the bars counted tasks from each task's latest "Done today" date,
    // so a task marked on two days counted only on the later one. The bars
    // now show XP per day, read from xp_events.
    testWidgets('shows the XP earned today above today\'s bar', (tester) async {
      await tester.runAsync(() => db.insertXpEvent(
            eventType: XpEventType.workedOn,
            xpAmount: 15,
            date: todayDateKey(),
          ));

      await pumpStats(tester);

      expect(find.text('15'), findsOneWidget);
    });

    /// Earns 15 XP today, 25 XP a week ago and 35 XP three weeks ago.
    Future<void> earnOverFourWeeks(WidgetTester tester) =>
        tester.runAsync(() async {
          final now = DateTime.now();
          for (final (weeksAgo, xp) in [(0, 15), (1, 25), (3, 35)]) {
            await db.insertXpEvent(
              eventType: XpEventType.workedOn,
              xpAmount: xp,
              date: dateKeyFor(
                  DateTime(now.year, now.month, now.day - 7 * weeksAgo)),
            );
          }
        });

    testWidgets('steps through the weeks with the arrows', (tester) async {
      await useTallWindow(tester);
      await earnOverFourWeeks(tester);
      await pumpStats(tester);
      IconButton arrow(String tooltip) => tester.widget<IconButton>(
          find.widgetWithIcon(
              IconButton,
              tooltip == 'Previous week'
                  ? Icons.chevron_left
                  : Icons.chevron_right));
      Future<void> tapArrow(String tooltip) async {
        await tester.tap(find.byTooltip(tooltip));
        await tester.pumpAndSettle();
      }

      expect(find.text('This Week'), findsOneWidget);
      expect(arrow('Next week').onPressed, isNull);

      await tapArrow('Previous week');
      expect(find.text('Last Week'), findsOneWidget);
      expect(find.text('25 XP earned'), findsOneWidget);
      expect(find.text('Active 1 day'), findsOneWidget);
      expect(find.text('25'), findsOneWidget);
      expect(find.text('15'), findsNothing);
      expect(find.text('Today'), findsNothing);
      expect(find.textContaining('completed today'), findsNothing);

      // A week without XP between two weeks with XP is not skipped.
      await tapArrow('Previous week');
      expect(find.text('0 XP earned'), findsOneWidget);

      await tapArrow('Previous week');
      expect(find.text('35 XP earned'), findsOneWidget);
      expect(arrow('Previous week').onPressed, isNull);

      await tapArrow('Next week');
      await tapArrow('Next week');
      await tapArrow('Next week');
      expect(find.text('This Week'), findsOneWidget);
    });

    testWidgets('slides between weeks with a swipe', (tester) async {
      await useTallWindow(tester);
      await earnOverFourWeeks(tester);
      await pumpStats(tester);
      final chart = find.byKey(const ValueKey('weekly_chart'));

      await tester.fling(chart, const Offset(200, 0), 1000);
      await tester.pumpAndSettle();
      expect(find.text('Last Week'), findsOneWidget);

      await tester.fling(chart, const Offset(-200, 0), 1000);
      await tester.pumpAndSettle();
      expect(find.text('This Week'), findsOneWidget);
    });

    testWidgets('has no arrows while this week is the only one',
        (tester) async {
      await pumpStats(tester);

      expect(find.text('This Week'), findsOneWidget);
      expect(find.byTooltip('Previous week'), findsNothing);
      expect(find.byTooltip('Next week'), findsNothing);
    });
  });

  group('level number', () {
    Future<void> earn(WidgetTester tester, int xp) => tester.runAsync(() =>
        db.insertXpEvent(
            eventType: XpEventType.workedOn,
            xpAmount: xp,
            date: todayDateKey()));

    testWidgets('is 1 before any XP is earned', (tester) async {
      await pumpStats(tester);

      expect(find.text('Level 1'), findsOneWidget);
    });

    testWidgets('goes up with the rank', (tester) async {
      await earn(tester, 300);
      await pumpStats(tester);

      expect(find.text('Level 3'), findsOneWidget);
      expect(find.text('Pathfinder'), findsOneWidget);
    });

    testWidgets('is 8 at the top rank', (tester) async {
      await earn(tester, 12000);
      await pumpStats(tester);

      expect(find.text('Level 8'), findsOneWidget);
      expect(find.text('Max rank reached!'), findsOneWidget);
    });
  });

  testWidgets('counts the active days this week and shows no streaks',
      (tester) async {
    await useTallWindow(tester);
    await tester.runAsync(() => db.insertXpEvent(
        eventType: XpEventType.workedOn, xpAmount: 10, date: todayDateKey()));

    await pumpStats(tester);

    expect(find.text('Active 1 day this week'), findsOneWidget);
    expect(find.textContaining('Streak'), findsNothing);
    expect(find.textContaining('of 7 days'), findsNothing);
  });

  group('character picker', () {
    Finder character(String name) => find.byWidgetPredicate((w) =>
        w is Image &&
        w.image is AssetImage &&
        (w.image as AssetImage).assetName ==
            'assets/rank_characters/$name.webp');

    /// Opens the picker, then selects Female and Mage without saving.
    Future<void> selectFemaleMage(WidgetTester tester) async {
      await useTallWindow(tester);
      await pumpStats(tester);
      await tester.tap(find.byTooltip('Change character'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Female'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Mage'));
      await tester.pumpAndSettle();
    }

    testWidgets('applies the selection only on Save', (tester) async {
      await selectFemaleMage(tester);

      // The picker shows the selection; the rank card shows the saved one.
      expect(find.text('Choose Your Character'), findsOneWidget);
      expect(character('mage_female_3'), findsOneWidget);
      expect(character('adventurer_male_0'), findsOneWidget);

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(find.text('Choose Your Character'), findsNothing);
      expect(character('mage_female_0'), findsOneWidget);
    });

    testWidgets('its button shows the icon of the saved class', (tester) async {
      String buttonIcon() {
        final icon = tester.widget<ImageIcon>(find.descendant(
          of: find.byTooltip('Change character'),
          matching: find.byType(ImageIcon),
        ));
        return (icon.image! as AssetImage).assetName;
      }

      await selectFemaleMage(tester);
      expect(buttonIcon(), RankConfig.changeIconAsset(RankClass.adventurer));

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(buttonIcon(), RankConfig.changeIconAsset(RankClass.mage));
    });

    testWidgets('closing it without Save keeps the character', (tester) async {
      await selectFemaleMage(tester);

      // A tap above the sheet closes it.
      await tester.tapAt(const Offset(200, 20));
      await tester.pumpAndSettle();

      expect(find.text('Choose Your Character'), findsNothing);
      expect(character('adventurer_male_0'), findsOneWidget);
    });

    testWidgets('does not give away the later ranks', (tester) async {
      await selectFemaleMage(tester);

      expect(find.text('Choose Your Character'), findsOneWidget);
      expect(find.textContaining('Archmage'), findsNothing);
      expect(find.textContaining('Warlord'), findsNothing);
      expect(find.textContaining('Paragon'), findsNothing);
    });
  });

  group('Recent wins', () {
    testWidgets('lists each task with what was done, when, and its XP',
        (tester) async {
      await useTallWindow(tester);
      await tester.runAsync(() async {
        final report = await db.insertTask(Task(name: 'Write report'));
        await db.insertXpEvent(
            eventType: XpEventType.workedOn,
            xpAmount: 10,
            taskId: report,
            date: '2026-01-05');
        final taxes = await db.insertTask(Task(name: 'File taxes'));
        await db.insertXpEvent(
            eventType: XpEventType.taskComplete,
            xpAmount: 20,
            taskId: taxes,
            date: todayDateKey());
      });

      await pumpStats(tester);

      expect(find.text('Recent wins'), findsOneWidget);
      expect(find.text('File taxes'), findsOneWidget);
      expect(find.text('Finished · Today'), findsOneWidget);
      expect(find.text('+20 XP'), findsOneWidget);
      expect(find.text('Write report'), findsOneWidget);
      expect(find.text('Worked on · Jan 5'), findsOneWidget);
      expect(find.text('+10 XP'), findsOneWidget);
    });

    testWidgets('scrolls a long list inside its own box', (tester) async {
      await useTallWindow(tester);
      await tester.runAsync(() async {
        for (var i = 1; i <= 12; i++) {
          final id = await db.insertTask(Task(name: 'Win $i'));
          await db.insertXpEvent(
              eventType: XpEventType.workedOn,
              xpAmount: 10,
              taskId: id,
              date: '2026-01-05');
        }
      });
      await pumpStats(tester);

      final box = find.byKey(const ValueKey('recent_wins_list'));
      expect(tester.getSize(box).height, lessThanOrEqualTo(160));
      expect(find.text('Win 1').hitTestable(), findsNothing);
      final titleTop = tester.getTopLeft(find.text('Recent wins')).dy;

      await tester.drag(box, const Offset(0, -1000));
      await tester.pumpAndSettle();

      expect(find.text('Win 1').hitTestable(), findsOneWidget);
      // The page itself stays where it was.
      expect(tester.getTopLeft(find.text('Recent wins')).dy, titleTop);
    });

    testWidgets('is hidden before the first win', (tester) async {
      await useTallWindow(tester);
      await pumpStats(tester);

      expect(find.text('Recent wins'), findsNothing);
      expect(find.textContaining('this week'), findsNothing);
    });
  });

  group('Recently started', () {
    Future<void> addWin() async {
      final id = await db.insertTask(Task(name: 'File taxes'));
      await db.insertXpEvent(
          eventType: XpEventType.taskComplete,
          xpAmount: 20,
          taskId: id,
          date: todayDateKey());
    }

    Future<void> addStarted() async {
      final id = await db.insertTask(Task(name: 'Write report'));
      await db.startTask(id);
      await db.insertXpEvent(
          eventType: XpEventType.taskStarted,
          xpAmount: 5,
          taskId: id,
          date: todayDateKey());
    }

    testWidgets('is hidden when there are only wins', (tester) async {
      await useTallWindow(tester);
      await tester.runAsync(addWin);
      await pumpStats(tester);

      expect(find.text('Recent wins'), findsOneWidget);
      expect(find.text('Recently started'), findsNothing);
    });

    testWidgets('is shown alone when there are no wins', (tester) async {
      await useTallWindow(tester);
      await tester.runAsync(addStarted);
      await pumpStats(tester);

      expect(find.text('Recent wins'), findsNothing);
      expect(find.text('Recently started'), findsOneWidget);
      expect(find.text('Write report'), findsOneWidget);
      expect(find.text('Started · Today'), findsOneWidget);
      expect(find.text('+5 XP'), findsOneWidget);
    });

    testWidgets('sits to the right of the wins, with XP on the second line '
        'on a phone', (tester) async {
      await useTallWindow(tester);
      await tester.runAsync(() async {
        await addWin();
        await addStarted();
      });
      await pumpStats(tester);

      final wins = tester.getTopLeft(find.text('Recent wins'));
      final started = tester.getTopLeft(find.text('Recently started'));
      expect(started.dy, wins.dy);
      expect(started.dx, greaterThan(wins.dx));
      expect(find.text('Today · +20 XP'), findsOneWidget);
      expect(find.text('Today · +5 XP'), findsOneWidget);

      final colorScheme =
          Theme.of(tester.element(find.text('Recent wins'))).colorScheme;
      expect(tester.widget<Icon>(find.byIcon(Icons.check_circle)).color,
          colorScheme.primary);
      expect(tester.widget<Icon>(find.byIcon(Icons.play_circle_filled)).color,
          colorScheme.tertiary);
    });

    // Bug: on a phone the "Recently started" title and "Yesterday · +20 XP"
    // wrapped, and the card with fewer rows was shorter than the other.
    testWidgets('has one-line text and equal card heights on a phone',
        (tester) async {
      await useTallWindow(tester);
      await tester.runAsync(() async {
        await addWin();
        await addWin();
        await addStarted();
      });
      await pumpStats(tester);

      double height(String text) =>
          tester.getSize(find.text(text).first).height;
      expect(height('Recently started'), lessThan(25));
      expect(height('Today · +20 XP'), lessThan(25));

      Finder cardOf(String title) =>
          find.ancestor(of: find.text(title), matching: find.byType(Card));
      expect(tester.getSize(cardOf('Recently started')),
          tester.getSize(cardOf('Recent wins')));
    });

    testWidgets('keeps the full rows side by side in a wide window',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.runAsync(() async {
        await addWin();
        await addStarted();
      });
      await pumpStats(tester);

      expect(tester.getTopLeft(find.text('Recently started')).dy,
          tester.getTopLeft(find.text('Recent wins')).dy);
      expect(find.text('Finished · Today'), findsOneWidget);
      expect(find.text('Started · Today'), findsOneWidget);
    });

    testWidgets('names the action on each icon when the rows leave it out',
        (tester) async {
      await useTallWindow(tester);
      await tester.runAsync(() async {
        await addWin();
        await addStarted();
      });
      await pumpStats(tester);

      String? label(IconData icon) =>
          tester.widget<Icon>(find.byIcon(icon)).semanticLabel;
      expect(label(Icons.check_circle), 'Finished');
      expect(label(Icons.play_circle_filled), 'Started');
    });

    testWidgets('fits long names and old dates on a narrow phone',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final name = 'Write the quarterly report ' * 4;
      await tester.runAsync(() async {
        final won = await db.insertTask(Task(name: name));
        await db.insertXpEvent(
            eventType: XpEventType.workedOn,
            xpAmount: 100,
            taskId: won,
            date: '2026-01-05');
        final started = await db.insertTask(Task(name: name));
        await db.startTask(started);
        await db.insertXpEvent(
            eventType: XpEventType.taskStarted,
            xpAmount: 100,
            taskId: started,
            date: '2026-01-05');
      });

      await pumpStats(tester);

      // A row that overflows its card fails the test by itself.
      expect(find.text(name), findsNWidgets(2));
      for (final element in find.text('Jan 5 · +100 XP').evaluate()) {
        expect((element.renderObject! as RenderBox).size.height, lessThan(25));
      }
      expect(find.text('Jan 5 · +100 XP'), findsNWidgets(2));
    });

    testWidgets('scrolls each of two long lists on its own', (tester) async {
      await useTallWindow(tester);
      await tester.runAsync(() async {
        for (var i = 1; i <= 12; i++) {
          final won = await db.insertTask(Task(name: 'Win $i'));
          await db.insertXpEvent(
              eventType: XpEventType.workedOn,
              xpAmount: 10,
              taskId: won,
              date: '2026-01-05');
          final started = await db.insertTask(Task(name: 'Start $i'));
          await db.startTask(started);
          await db.insertXpEvent(
              eventType: XpEventType.taskStarted,
              xpAmount: 5,
              taskId: started,
              date: '2026-01-05');
        }
      });
      await pumpStats(tester);

      final winsBox = find.byKey(const ValueKey('recent_wins_list'));
      final startedBox = find.byKey(const ValueKey('recently_started_list'));
      expect(tester.getSize(winsBox).height, lessThanOrEqualTo(160));
      expect(tester.getSize(startedBox).height, lessThanOrEqualTo(160));
      expect(find.text('Start 1').hitTestable(), findsNothing);

      await tester.drag(startedBox, const Offset(0, -1000));
      await tester.pumpAndSettle();

      expect(find.text('Start 1').hitTestable(), findsOneWidget);
      // The wins list stays at its top.
      expect(find.text('Win 12').hitTestable(), findsOneWidget);
      expect(find.text('Win 1').hitTestable(), findsNothing);
    });
  });
}
