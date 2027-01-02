import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:task_roulette/data/database_helper.dart';
import 'package:task_roulette/main.dart';
import 'package:task_roulette/models/task.dart';
import 'package:task_roulette/providers/progression_provider.dart';
import 'package:task_roulette/providers/task_provider.dart';
import 'package:task_roulette/utils/display_utils.dart'
    show dateKeyFor, todayDateKey;

import '../helpers/async_pump.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    DatabaseHelper.testDatabasePath = inMemoryDatabasePath;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final db = DatabaseHelper();
    await db.reset();
  });

  /// Pumps the app and waits for async initialization. Mirrors the original
  /// app_test.dart pattern but uses the shared `pumpAsync` helper.
  Future<void> pumpApp(WidgetTester tester) async {
    await tester.runAsync(() => DatabaseHelper().database);
    await tester.pumpWidget(const TaskRouletteApp());
    await pumpAsync(tester, rounds: 20);
  }

  /// Returns the order of NavigationDestination labels found in the bottom
  /// nav bar by walking the NavigationBar's destinations list.
  List<String> bottomNavLabels(WidgetTester tester) {
    final bar = tester.widget<NavigationBar>(find.byType(NavigationBar));
    return bar.destinations
        .whereType<NavigationDestination>()
        .map((d) => d.label)
        .toList();
  }

  group('AppShell bottom nav', () {
    // Positions of two tabs in the bottom bar.
    const todayTab = 1;
    const statsTab = 3;

    // Baseline — confirms the app boots and all four tabs are present in
    // the bottom NavigationBar. (Scoped to the NavigationBar because
    // "Starred" also appears as the AppBar title of the StarredScreen.)
    testWidgets('renders all four bottom-nav tabs', (tester) async {
      await pumpApp(tester);

      final inBar = find.descendant(
        of: find.byType(NavigationBar),
        matching: find.byType(Text),
      );
      final labels = tester
          .widgetList<Text>(inBar)
          .map((t) => t.data)
          .where((s) => s != null)
          .toSet();
      expect(labels.contains('Starred'), isTrue);
      expect(labels.contains('Today'), isTrue);
      expect(labels.contains('All Tasks'), isTrue);
      expect(labels.contains('Stats'), isTrue);
    });

    // Regression — the reorder put Starred at index 0; if a future change
    // shuffles the destinations or constants without updating the build()
    // order, this catches it.
    testWidgets('destinations are in Starred, Today, All Tasks, Stats order',
        (tester) async {
      await pumpApp(tester);

      expect(
        bottomNavLabels(tester),
        equals(<String>['Starred', 'Today', 'All Tasks', 'Stats']),
      );
    });

    // Mechanism — the new _defaultTab = _tabStarred constant must wire
    // through to NavigationBar.selectedIndex on first frame.
    testWidgets('Starred tab is selected by default on launch',
        (tester) async {
      await pumpApp(tester);

      final bar = tester.widget<NavigationBar>(find.byType(NavigationBar));
      expect(bar.selectedIndex, 0,
          reason: 'Starred tab (index 0) should be the default landing tab.');
    });

    // Regression — with empty DB, the *visible* screen on launch must be the
    // Starred screen's empty state, not Today's 5. This is the exact
    // assertion that failed when the tab order was flipped — proof that the
    // default landing tab actually swapped.
    testWidgets(
        'shows Starred empty state on launch with empty DB '
        '(not Today\'s 5 empty state)', (tester) async {
      await pumpApp(tester);

      expect(find.text('No starred tasks yet'), findsOneWidget);
      expect(find.text('No tasks for today!'), findsNothing);
    });

    /// Invokes the NavigationBar's onDestinationSelected callback directly
    /// for a given index. Tapping the NavigationDestination through
    /// hit-testing is flaky under FakeAsync (the InkWell + ripple need
    /// real-time pumping). Invoking the callback exercises the exact same
    /// code path — animateToPage(index, ...) — without that fragility.
    ///
    /// We then advance the PageController animation by pumping with an
    /// explicit duration (animation runs for 300ms), then run async rounds
    /// to drain any onPageChanged DB-load side-effects.
    Future<void> selectDestination(WidgetTester tester, int index) async {
      final bar = tester.widget<NavigationBar>(find.byType(NavigationBar));
      bar.onDestinationSelected!(index);
      // Advance the 300ms animation in 50ms steps so onPageChanged fires.
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      // Drain post-page-change async work (DB loads in newly built screens).
      await pumpAsync(tester, rounds: 20);
    }

    for (final size in [const Size(360, 640), const Size(1280, 800)]) {
      testWidgets('Stats and path picker fit at ${size.width.toInt()} px',
          (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await pumpApp(tester);

        await selectDestination(tester, statsTab);
        await tester.pumpAndSettle();
        expect(find.text('Choose Your Character'), findsOneWidget);
        await tester.ensureVisible(find.text('Mage'));
        await tester.tap(find.text('Mage'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();

        expect(find.byTooltip('Change character'), findsOneWidget);
        expect(find.text('0 completed today'), findsOneWidget);
        final chart = find.ancestor(
          of: find.text('This Week'),
          matching: find.byType(Card),
        );
        expect(
          find.descendant(of: chart, matching: find.text('Today')),
          findsOneWidget,
        );
        expect(find.text('Choose Your Character'), findsNothing);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('Stats celebrates a new rank only on the next visit', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({'progression_rank_class': 0});
      await pumpApp(tester);
      await tester.runAsync(() => DatabaseHelper().insertXpEvent(
        eventType: 'worked_on',
        xpAmount: 100,
        date: '2026-04-01',
      ));
      final banner = find.textContaining('Congratulations! You reached');
      expect(banner, findsNothing);

      await selectDestination(tester, statsTab);
      expect(banner, findsOneWidget);
      expect(find.text('Congratulations! You reached Level 2: Squire!'),
          findsOneWidget);

      await selectDestination(tester, 0);
      await selectDestination(tester, statsTab);
      expect(banner, findsNothing);
    });

    testWidgets('a swipe on the Stats chart changes the week, not the tab',
        (tester) async {
      SharedPreferences.setMockInitialValues({'progression_rank_class': 0});
      // The chart shows this week alone until an earlier week has XP.
      final now = DateTime.now();
      await tester.runAsync(() => DatabaseHelper().insertXpEvent(
        eventType: 'worked_on',
        xpAmount: 10,
        date: dateKeyFor(DateTime(now.year, now.month, now.day - 7)),
      ));
      await pumpApp(tester);
      await selectDestination(tester, statsTab);
      await tester.pumpAndSettle();
      final chart = find.byKey(const ValueKey('weekly_chart'));
      await tester.ensureVisible(chart);
      await tester.pumpAndSettle();
      int selectedTab() => tester
          .widget<NavigationBar>(find.byType(NavigationBar))
          .selectedIndex;

      await tester.fling(chart, const Offset(200, 0), 1000);
      await tester.pumpAndSettle();
      expect(find.text('Last Week'), findsOneWidget);
      expect(selectedTab(), statsTab);

      // The first week with XP: there is no earlier one to slide to.
      await tester.fling(chart, const Offset(200, 0), 1000);
      await tester.pumpAndSettle();
      expect(find.text('Last Week'), findsOneWidget);
      expect(selectedTab(), statsTab);
    });

    testWidgets('a dot marks the Stats tab from a level-up until it is opened',
        (tester) async {
      SharedPreferences.setMockInitialValues({'progression_rank_class': 0});
      await pumpApp(tester);
      bool dotShown() => tester
          .widget<Badge>(find.ancestor(
            of: find.byIcon(Icons.bar_chart_outlined),
            matching: find.byType(Badge),
          ))
          .isLabelVisible;
      Future<void> earn(String eventType, int xp) async {
        final progression = tester
            .element(find.byType(NavigationBar))
            .read<ProgressionProvider>();
        await tester.runAsync(() => DatabaseHelper().insertXpEvent(
          eventType: eventType,
          xpAmount: xp,
          date: todayDateKey(),
        ));
        // Not awaited: it only finishes while the test pumps.
        progression.refresh();
        await pumpAsync(tester, rounds: 20);
      }

      await earn('worked_on', 99);
      expect(dotShown(), isFalse);

      await earn('task_started', 1);
      expect(dotShown(), isTrue);

      await selectDestination(tester, statsTab);
      await selectDestination(tester, 0);
      expect(dotShown(), isFalse);
    });

    // Bug: closing the message moved the chart back to this week.
    testWidgets('closing the new-rank card keeps the week being shown',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(411, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SharedPreferences.setMockInitialValues({'progression_rank_class': 0});
      final now = DateTime.now();
      await tester.runAsync(() => DatabaseHelper().insertXpEvent(
        eventType: 'worked_on',
        xpAmount: 100,
        date: dateKeyFor(DateTime(now.year, now.month, now.day - 7)),
      ));
      await pumpApp(tester);
      await selectDestination(tester, statsTab);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Previous week'));
      await tester.pumpAndSettle();
      expect(find.text('Last Week'), findsOneWidget);

      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();

      expect(find.textContaining('Congratulations!'), findsNothing);
      expect(find.text('Last Week'), findsOneWidget);
    });

    // Bug: the message had no close button and stayed until the user left Stats.
    testWidgets('the new-rank card on Stats can be closed', (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({'progression_rank_class': 0});
      await pumpApp(tester);
      await tester.runAsync(() => DatabaseHelper().insertXpEvent(
        eventType: 'worked_on',
        xpAmount: 100,
        date: '2026-04-01',
      ));
      await selectDestination(tester, statsTab);
      final message = find.textContaining('Congratulations! You reached');
      final card = find.ancestor(of: message, matching: find.byType(Card));
      expect(card, findsOneWidget);

      await tester.tap(
        find.descendant(of: card, matching: find.byTooltip('Close')),
      );
      await tester.pump();
      expect(message, findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('selecting Today opens its screen without the Stats picker',
        (tester) async {
      await pumpApp(tester);

      await selectDestination(tester, todayTab);
      await tester.pumpAndSettle();

      final bar = tester.widget<NavigationBar>(find.byType(NavigationBar));
      expect(bar.selectedIndex, todayTab);

      final pageView = tester.widget<PageView>(find.byType(PageView));
      expect(pageView.controller!.page, closeTo(todayTab, 0.01));
      expect(find.text('Choose Your Character'), findsNothing);
    });

    // Mechanism — selecting All Tasks (index 2) animates to the third
    // page. Guards against _tabAllTasks drifting from the
    // children/destinations list order.
    testWidgets('selecting All Tasks destination animates PageView to index 2',
        (tester) async {
      await pumpApp(tester);

      await selectDestination(tester, 2);

      final bar = tester.widget<NavigationBar>(find.byType(NavigationBar));
      expect(bar.selectedIndex, 2);
      final pageView = tester.widget<PageView>(find.byType(PageView));
      expect(pageView.controller!.page, closeTo(2.0, 0.01));
    });

    // Edge case — after navigating to Today, selecting Starred (index 0)
    // again must return there. Catches a scenario where a stale hard-coded
    // index in animateToPage would misroute the navigation.
    testWidgets('tab switching round-trips: Starred -> Today -> Starred',
        (tester) async {
      await pumpApp(tester);

      // Start on Starred (default), switch to Today.
      await selectDestination(tester, todayTab);
      {
        final bar = tester.widget<NavigationBar>(find.byType(NavigationBar));
        expect(bar.selectedIndex, todayTab);
      }

      // Switch back to Starred.
      await selectDestination(tester, 0);

      final bar = tester.widget<NavigationBar>(find.byType(NavigationBar));
      expect(bar.selectedIndex, 0);
      final pageView = tester.widget<PageView>(find.byType(PageView));
      expect(pageView.controller!.page, closeTo(0.0, 0.01));
    });

    // Regression — destinations use star/star_outline at index 0 and
    // today/today_outlined at index 1. If the order of destinations is
    // accidentally reverted without flipping the icons, this catches it
    // because the *selected* destination (Starred) renders the filled
    // selectedIcon.
    testWidgets('selected destination icon is Icons.star (filled) on launch',
        (tester) async {
      await pumpApp(tester);

      // Filled star icon is shown for the selected Starred tab.
      expect(find.byIcon(Icons.star), findsOneWidget);
      // Outlined today icon is shown for the unselected Today tab.
      expect(find.byIcon(Icons.today_outlined), findsOneWidget);
      // The unselected variants for Starred + the filled today must NOT
      // both appear (would imply wrong tab is selected).
      expect(find.byIcon(Icons.star_outline), findsNothing);
      expect(find.byIcon(Icons.today), findsNothing);
    });

    group('Today pending count', () {
      Future<void> pin(List<int> ids) => DatabaseHelper().saveTodaysFiveState(
            date: todayDateKey(),
            taskIds: ids,
            completedIds: {},
            workedOnIds: {},
            pinnedIds: ids.toSet(),
          );

      Finder badgeText(String text) => find.descendant(
            of: find.descendant(
              of: find.byType(NavigationBar),
              matching: find.byType(Badge),
            ),
            matching: find.text(text),
          );

      testWidgets('is hidden when nothing is pending', (tester) async {
        await pumpApp(tester);

        expect(
          find.descendant(
              of: find.byType(Badge), matching: find.byType(Text)),
          findsNothing,
        );
      });

      testWidgets('shows on launch, before the Today tab is opened',
          (tester) async {
        await tester.runAsync(() async {
          final db = DatabaseHelper();
          await pin([
            await db.insertTask(Task(name: 'A')),
            await db.insertTask(Task(name: 'B')),
          ]);
        });
        await pumpApp(tester);

        expect(badgeText('2'), findsOneWidget);
      });

      testWidgets('follows pins, "Done today" and its undo', (tester) async {
        await pumpApp(tester);
        late int a;
        await tester.runAsync(() async {
          final db = DatabaseHelper();
          a = await db.insertTask(Task(name: 'A'));
          await pin([a, await db.insertTask(Task(name: 'B'))]);
        });
        await pumpAsync(tester);
        expect(badgeText('2'), findsOneWidget);

        final provider =
            tester.element(find.byType(AppShell)).read<TaskProvider>();
        await tester.runAsync(() => provider.markWorkedOn(a));
        await pumpAsync(tester);
        expect(badgeText('1'), findsOneWidget);

        await tester.runAsync(() => provider.unmarkWorkedOn(a));
        await pumpAsync(tester);
        expect(badgeText('2'), findsOneWidget);
      });

      /// Saves one task and pins it, before the app is pumped.
      Future<int> seedPinnedTask(WidgetTester tester) async {
        late int id;
        await tester.runAsync(() async {
          id = await DatabaseHelper().insertTask(Task(name: 'A'));
          await pin([id]);
        });
        return id;
      }

      testWidgets('hides after the last task is "Done for good!", until undone',
          (tester) async {
        final id = await seedPinnedTask(tester);
        await pumpApp(tester);
        expect(badgeText('1'), findsOneWidget);

        final provider =
            tester.element(find.byType(AppShell)).read<TaskProvider>();
        await tester.runAsync(() => provider.completeTask(id));
        await pumpAsync(tester);
        expect(
          find.descendant(
              of: find.byType(Badge), matching: find.byType(Text)),
          findsNothing,
        );

        await tester.runAsync(() => provider.uncompleteTask(id));
        await pumpAsync(tester);
        expect(badgeText('1'), findsOneWidget);
      });

      testWidgets('stays on the icon while the Today tab is selected',
          (tester) async {
        await seedPinnedTask(tester);
        await pumpApp(tester);

        tester
            .widget<NavigationBar>(find.byType(NavigationBar))
            .onDestinationSelected!(todayTab);
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        await pumpAsync(tester);

        expect(find.byIcon(Icons.today), findsOneWidget);
        expect(badgeText('1'), findsOneWidget);
      });

      testWidgets('is recounted when the app is resumed', (tester) async {
        final id = await seedPinnedTask(tester);
        await pumpApp(tester);

        // A direct database write tells no listener about the change.
        await tester.runAsync(() => DatabaseHelper().markWorkedOn(id));
        await pumpAsync(tester);
        expect(badgeText('1'), findsOneWidget);

        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        tester.binding
            .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await pumpAsync(tester);
        expect(badgeText('1'), findsNothing);
      });

      testWidgets('shows tasks pulled from another device once the view '
          'refreshes', (tester) async {
        await pumpApp(tester);
        await tester.runAsync(() async {
          final db = DatabaseHelper();
          final id = await db.insertTask(Task(name: 'Remote'));
          final syncId = (await db.getTaskById(id))!.syncId!;
          // Older than the local save time, so the pull writes Today's 5
          // without changing `todaysFiveRevision`.
          await db.upsertTodaysFiveFromRemote(
            todayDateKey(),
            [
              {
                'task_sync_id': syncId,
                'is_completed': false,
                'is_worked_on': false,
                'is_pinned': true,
                'sort_order': 0,
              }
            ],
            remoteUpdatedAt: 0,
            localPersistedAt: 1,
          );
        });
        await pumpAsync(tester);
        expect(badgeText('1'), findsNothing);

        // AppShell's `SyncService.onDataChanged` callback makes this call.
        final provider =
            tester.element(find.byType(AppShell)).read<TaskProvider>();
        await tester.runAsync(() => provider.refreshCurrentView());
        await pumpAsync(tester);
        expect(badgeText('1'), findsOneWidget);
      });
    });
  });
}
