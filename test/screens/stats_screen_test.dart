import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:task_roulette/data/database_helper.dart';
import 'package:task_roulette/data/xp_config.dart';
import 'package:task_roulette/providers/progression_provider.dart';
import 'package:task_roulette/providers/theme_provider.dart';
import 'package:task_roulette/screens/stats_screen.dart';
import 'package:task_roulette/utils/display_utils.dart' show todayDateKey;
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
  });
}
