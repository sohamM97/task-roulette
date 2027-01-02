import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi_web/sqflite_ffi_web.dart';
import 'data/database_helper.dart';
import 'platform/platform_utils.dart'
    if (dart.library.io) 'platform/platform_utils_native.dart' as platform;
import 'providers/auth_provider.dart';
import 'providers/progression_provider.dart';
import 'providers/task_provider.dart';
import 'providers/theme_provider.dart';
import 'screens/starred_screen.dart';
import 'screens/stats_screen.dart';
import 'screens/task_list_screen.dart';
import 'screens/todays_five_screen.dart';
// import 'services/notification_service.dart'; // Disabled — see notification_service.dart header.
import 'services/sync_service.dart';
import 'utils/display_utils.dart' show debugLog;

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (kIsWeb) {
    databaseFactory = databaseFactoryFfiWeb;
  } else if (platform.isDesktopPlatform) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }
  // await NotificationService.init(); // Disabled — see notification_service.dart header.
  runApp(const TaskRouletteApp());
}

class TaskRouletteApp extends StatelessWidget {
  const TaskRouletteApp({super.key});

  static ThemeData _buildTheme(Brightness brightness) {
    return ThemeData(
      colorScheme: ColorScheme.fromSeed(
        seedColor: Colors.deepPurple,
        brightness: brightness,
      ),
      useMaterial3: true,
      cardTheme: CardThemeData(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
        ),
        clipBehavior: Clip.antiAlias,
      ),
      snackBarTheme: const SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => TaskProvider()),
        ChangeNotifierProvider(create: (_) => ThemeProvider()),
        ChangeNotifierProvider(create: (_) => AuthProvider()),
        ChangeNotifierProvider(create: (_) => ProgressionProvider()),
        ProxyProvider<AuthProvider, SyncService>(
          update: (_, auth, previous) => previous ?? SyncService(auth),
          dispose: (_, sync) => sync.dispose(),
        ),
      ],
      child: Consumer<ThemeProvider>(
        builder: (context, themeProvider, _) {
          return MaterialApp(
            title: 'TaskRoulette',
            debugShowCheckedModeBanner: false,
            theme: _buildTheme(Brightness.light),
            darkTheme: _buildTheme(Brightness.dark),
            themeMode: themeProvider.themeMode,
            home: const AppShell(),
          );
        },
      ),
    );
  }
}

class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> with WidgetsBindingObserver {
  // Tab indices for the bottom nav / PageView. Update both [_tabIndex] values
  // AND the order of children/destinations in [build] if you reorder tabs.
  static const _tabStarred = 0;
  static const _tabToday = 1;
  static const _tabAllTasks = 2;
  static const _tabStats = 3;
  static const _defaultTab = _tabStarred;

  int _currentIndex = _defaultTab;
  final _todaysFiveKey = GlobalKey<TodaysFiveScreenState>();
  final _starredKey = GlobalKey<StarredScreenState>();
  final _taskListKey = GlobalKey<TaskListScreenState>();
  final _statsKey = GlobalKey<StatsScreenState>();
  final _pageController = PageController(initialPage: _defaultTab);

  late final TaskProvider _taskProvider;
  final _todaysFiveRevision = DatabaseHelper().todaysFiveRevision;

  /// Number shown on the Today tab's icon. Read from the database because
  /// [TodaysFiveScreen] is not built until the user first opens that tab.
  int _todayPendingCount = 0;

  /// Counts calls to [_refreshTodayPendingCount], so a slow read cannot
  /// overwrite the result of a newer one.
  int _pendingCountRequest = 0;

  @override
  void initState() {
    super.initState();
    _taskProvider = context.read<TaskProvider>();
    _taskProvider.addListener(_refreshTodayPendingCount);
    _todaysFiveRevision.addListener(_refreshTodayPendingCount);
    _refreshTodayPendingCount();
    // Disabled — see notification_service.dart header.
    // NotificationService.onNotificationTap = _navigateToToday;
    WidgetsBinding.instance.addObserver(this);
    _initAuth();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Flush any debounced push when the app is backgrounded so a mutation made
    // within the 5s debounce window isn't lost if the app is killed.
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      context.read<SyncService>().flushPush();
    } else if (state == AppLifecycleState.resumed) {
      // Treat a foreground resume like an app open: request a throttled full
      // pull so a device that's been backgrounded reconciles missed changes.
      context.read<SyncService>().pull(fullPullOnOpen: true);
      // The date may have changed while the app was in the background.
      _refreshTodayPendingCount();
    }
  }

  /// Re-reads [_todayPendingCount] and rebuilds if it changed.
  Future<void> _refreshTodayPendingCount() async {
    final request = ++_pendingCountRequest;
    try {
      final count = await DatabaseHelper().getTodaysFivePendingCount();
      if (!mounted || request != _pendingCountRequest) return;
      if (count != _todayPendingCount) {
        setState(() => _todayPendingCount = count);
      }
    } catch (e) {
      debugLog('Failed to count pending Today\'s 5 tasks: $e');
    }
  }

  /// Shows [icon] with the pending count on it, or [icon] alone at zero.
  Widget _withTodayPendingCount(IconData icon) => Badge.count(
        count: _todayPendingCount,
        isLabelVisible: _todayPendingCount > 0,
        child: Icon(icon),
      );

  /// Shows [icon] with a dot on it while a new level waits to be seen on
  /// Stats, or [icon] alone.
  Widget _withNewLevelDot(IconData icon) =>
      Selector<ProgressionProvider, bool>(
        selector: (_, progression) => progression.hasNewRank,
        builder: (_, hasNewRank, _) => Badge(
          isLabelVisible: hasNewRank,
          child: Icon(icon, semanticLabel: hasNewRank ? 'New level' : null),
        ),
      );

  // Disabled with notification handling. Restore alongside the call sites
  // above and in [dispose] if/when notifications are re-enabled.
  // void _navigateToToday() {
  //   if (!mounted) return;
  //   _todaysFiveKey.currentState?.refreshSnapshots();
  //   _pageController.animateToPage(
  //     _tabToday,
  //     duration: const Duration(milliseconds: 300),
  //     curve: Curves.easeInOut,
  //   );
  // }

  Future<void> _initAuth() async {
    final authProvider = context.read<AuthProvider>();
    final syncService = context.read<SyncService>();
    final taskProvider = context.read<TaskProvider>();
    final progressionProvider = context.read<ProgressionProvider>();

    // Load root tasks early so TaskListScreen doesn't need to call it
    // in initState (which would race with navigateToTask from Today's 5).
    taskProvider.loadRootTasks();

    // Initialize progression system (class choice and XP totals)
    progressionProvider.init();

    // Wire up mutation callback so sync triggers on local changes
    taskProvider.onMutation = () => syncService.schedulePush();

    // TaskProvider awards and revokes task XP; reload the rank when it does.
    taskProvider.onXpChanged = () => progressionProvider.refresh();

    // Wire up data-changed callback so UI refreshes on remote changes
    syncService.onDataChanged = () {
      if (!mounted) return;
      taskProvider.refreshCurrentView();
      // A pull may have brought XP earned or revoked on another device, or a
      // character chosen there.
      progressionProvider.init();
    };
    progressionProvider.onCharacterSaved = () => syncService.schedulePush();

    try {
      await authProvider.init();
      if (authProvider.isSignedIn && mounted) {
        final needsMigration = await syncService.needsInitialMigration();
        if (needsMigration) {
          await syncService.initialMigration();
        }
        syncService.startPeriodicPull();
      }
    } catch (e) {
      // SEC-fix LOW-21: use debugLog to prevent leaking auth/sync error
      // details (keyring paths, Firestore errors) to logcat in release.
      debugLog('Failed to initialize auth/sync: $e');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _taskProvider.removeListener(_refreshTodayPendingCount);
    _todaysFiveRevision.removeListener(_refreshTodayPendingCount);
    // Disabled — see notification_service.dart header.
    // NotificationService.onNotificationTap = null;
    _pageController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: NotificationListener<ScrollEndNotification>(
        onNotification: (notification) {
          if (notification.depth == 0 &&
              _pageController.page?.round() == _tabStats) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && _pageController.page?.round() == _tabStats) {
                _statsKey.currentState?.onVisit(
                  isVisible: () =>
                      mounted &&
                      _pageController.hasClients &&
                      _pageController.page == _tabStats,
                );
              }
            });
          }
          return false;
        },
        child: PageView(
          controller: _pageController,
          physics: const _LessAggressivePagePhysics(),
          onPageChanged: (index) {
            if (index == _tabToday) {
              _todaysFiveKey.currentState?.refreshSnapshots();
            } else if (index == _tabAllTasks) {
              _taskListKey.currentState?.loadTodaysFiveIds();
            }
            setState(() {
              _currentIndex = index;
            });
          },
          // Children order MUST match the _tab* indices above.
          children: [
            StarredScreen(
              key: _starredKey,
              onNavigateToTask: (task) async {
                await context.read<TaskProvider>().navigateToTask(task);
                if (!mounted) return;
                _pageController.animateToPage(
                  _tabAllTasks,
                  duration: const Duration(milliseconds: 300),
                  curve: Curves.easeInOut,
                );
              },
            ),
            TodaysFiveScreen(
              key: _todaysFiveKey,
              onNavigateToTask: (task) async {
                await context.read<TaskProvider>().navigateToTask(task);
                if (!mounted) return;
                _pageController.animateToPage(
                  _tabAllTasks,
                  duration: const Duration(milliseconds: 300),
                  curve: Curves.easeInOut,
                );
              },
            ),
            TaskListScreen(key: _taskListKey),
            StatsScreen(key: _statsKey),
          ],
        ),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _currentIndex,
        onDestinationSelected: (index) {
          // Refresh happens in onPageChanged — no need to duplicate here.
          _pageController.animateToPage(
            index,
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeInOut,
          );
        },
        // Destination order MUST match the _tab* indices above.
        destinations: [
          const NavigationDestination(
            icon: Icon(Icons.star_outline),
            selectedIcon: Icon(Icons.star),
            label: 'Starred',
          ),
          NavigationDestination(
            icon: _withTodayPendingCount(Icons.today_outlined),
            selectedIcon: _withTodayPendingCount(Icons.today),
            label: 'Today',
          ),
          const NavigationDestination(
            icon: Icon(Icons.list_outlined),
            selectedIcon: Icon(Icons.list),
            label: 'All Tasks',
          ),
          NavigationDestination(
            icon: _withNewLevelDot(Icons.bar_chart_outlined),
            selectedIcon: _withNewLevelDot(Icons.bar_chart),
            label: 'Stats',
          ),
        ],
      ),
    );
  }
}

/// PageScrollPhysics with a higher drag start threshold so small
/// horizontal movements (common with thumb taps) don't steal taps
/// from child widgets like task cards.
class _LessAggressivePagePhysics extends PageScrollPhysics {
  const _LessAggressivePagePhysics({super.parent});

  @override
  _LessAggressivePagePhysics applyTo(ScrollPhysics? ancestor) {
    return _LessAggressivePagePhysics(parent: buildParent(ancestor));
  }

  @override
  double get dragStartDistanceMotionThreshold => 24.0;
}
