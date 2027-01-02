import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../data/character_choice.dart';
import '../data/database_helper.dart';
import '../data/xp_config.dart';
import '../utils/display_utils.dart' show dateKeyFor;

/// Manages XP, rank, recent wins, and weekly stats for the progression system.
///
/// Follows the same ChangeNotifier pattern as TaskProvider and ThemeProvider.
/// Call [init] once on app startup (from _initAuth in main.dart).
class ProgressionProvider extends ChangeNotifier {
  final DatabaseHelper _db = DatabaseHelper();

  // --- XP & Rank state ---
  int _totalXp = 0;
  int get totalXp => _totalXp;

  String _rankTitle = 'Novice';
  int _tierIndex = 0;
  int _currentMin = 0;
  int? _nextMin;

  String get rankTitle => _rankTitle;
  int get tierIndex => _tierIndex;
  int get currentMin => _currentMin;
  int? get nextMin => _nextMin;

  /// Progress fraction (0.0–1.0) within the current rank tier.
  double get rankProgress =>
      RankConfig.progressFraction(_totalXp, _currentMin, _nextMin);

  // --- Class selection ---
  RankClass _rankClass = RankClass.adventurer;
  RankClass get rankClass => _rankClass;

  RankGender _rankGender = RankGender.male;
  RankGender get rankGender => _rankGender;

  static const _celebratedTierKey = 'progression_celebrated_tier';
  int _celebratedTier = 0;

  /// Whether the user has reached a rank that the Stats tab has not
  /// celebrated yet.
  bool get hasNewRank => _tierIndex > _celebratedTier;

  /// Whether the user has chosen a class yet (false = show class picker).
  bool _classChosen = false;
  bool get classChosen => _classChosen;

  /// The most rows kept in each of [recentWins] and [recentlyStarted].
  static const _recentLimit = 20;
  List<RecentWin> _recentWins = const [];
  List<RecentStart> _recentlyStarted = const [];

  /// The latest tasks worked on or finished, newest first.
  List<RecentWin> get recentWins => _recentWins;

  /// The latest tasks started and still in progress, newest first.
  List<RecentStart> get recentlyStarted => _recentlyStarted;

  // --- Weekly stats ---
  int _completedToday = 0;
  int get completedToday => _completedToday;

  List<WeekXp> _weeks = _groupByWeek(const {});

  /// Every week from this one back to the first with XP, newest first. Weeks
  /// without XP in between are included. Never empty.
  List<WeekXp> get weeks => _weeks;

  /// Loads the character and XP saved on this device. Call it at startup, and
  /// again after a sync changed them.
  /// XP counts from the first launch with this feature; tasks done before
  /// it earn nothing.
  Future<void> init() async {
    final choice = await CharacterChoice.load();
    if (choice != null) _showCharacter(choice);

    await refresh();
  }

  /// Reloads all progression data from the database.
  Future<void> refresh() async {
    final prefs = await SharedPreferences.getInstance();
    _celebratedTier = prefs.getInt(_celebratedTierKey) ?? 0;
    _totalXp = await _db.getTotalXp();
    _updateRank();

    _recentWins = await _db.getRecentWins(limit: _recentLimit);
    _recentlyStarted = await _db.getRecentlyStarted(limit: _recentLimit);

    final completions =
        await _db.getCompletionsForWeek(dateKeyFor(_currentMonday()));
    _completedToday = completions[DateTime.now().weekday - 1];
    _weeks = _groupByWeek(await _db.getXpByDay());

    notifyListeners();
  }

  Future<int?> takeUncelebratedTier({required bool Function() isVisible}) async {
    final prefs = await SharedPreferences.getInstance();
    if (!isVisible() || _tierIndex <= (prefs.getInt(_celebratedTierKey) ?? 0)) {
      return null;
    }
    final tier = _tierIndex;
    _celebratedTier = tier;
    await prefs.setInt(_celebratedTierKey, tier);
    notifyListeners();
    return tier;
  }

  /// Called after the user saves a character, so that it can be synced.
  VoidCallback? onCharacterSaved;

  /// Sets the user's character and saves it on this device.
  Future<void> setCharacter(RankClass rankClass, RankGender gender) async {
    final choice = await CharacterChoice.create(rankClass, gender);
    final saved = choice.save();
    _showCharacter(choice);
    notifyListeners();
    await saved;
    onCharacterSaved?.call();
  }

  void _showCharacter(CharacterChoice choice) {
    _rankClass = choice.rankClass;
    _rankGender = choice.gender;
    _classChosen = true;
    _updateRank();
  }

  /// Awards XP for an action. Call this after task mutations.
  ///
  /// [eventType] is one of [XpEventType] constants.
  /// [xpAmount] is the XP to award.
  /// [taskId] is optional (null for special events like all-Today's-5-complete).
  Future<void> awardXp(String eventType, int xpAmount, {int? taskId}) async {
    await _db.insertXpEvent(
      eventType: eventType,
      xpAmount: xpAmount,
      taskId: taskId,
      date: _todayDateKey(),
    );
    await refresh();
  }

  void _updateRank() {
    final rank = RankConfig.rankFor(_totalXp, _rankClass);
    _rankTitle = rank.title;
    _tierIndex = rank.tierIndex;
    _currentMin = rank.currentMin;
    _nextMin = rank.nextMin;
  }

  /// Returns YYYY-MM-DD for today.
  static String _todayDateKey() {
    final now = DateTime.now();
    return '${now.year.toString().padLeft(4, '0')}-'
        '${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')}';
  }

  /// Returns midnight on the Monday of the current week.
  static DateTime _currentMonday() {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day - now.weekday + 1);
  }

  /// Builds [weeks] from [xpByDay], which has the oldest day first.
  static List<WeekXp> _groupByWeek(Map<String, int> xpByDay) {
    final weeks = <WeekXp>[];
    var monday = _currentMonday();
    while (true) {
      // DateTime(year, month, day + n) stays at midnight when the clocks
      // change; adding a Duration of n days does not.
      final days = [
        for (var i = 0; i < 7; i++)
          dateKeyFor(DateTime(monday.year, monday.month, monday.day + i)),
      ];
      weeks.add((
        monday: monday,
        dailyXp: [for (final day in days) xpByDay[day] ?? 0],
        activeDays: days.where(xpByDay.containsKey).length,
      ));
      if (xpByDay.isEmpty || xpByDay.keys.first.compareTo(days.first) >= 0) {
        return weeks;
      }
      monday = DateTime(monday.year, monday.month, monday.day - 7);
    }
  }
}
