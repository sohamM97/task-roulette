import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../data/database_helper.dart';
import '../data/xp_config.dart';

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

  static const _rankClassKey = 'progression_rank_class';
  static const _rankGenderKey = 'progression_rank_gender';
  static const _celebratedTierKey = 'progression_celebrated_tier';

  /// Whether the user has chosen a class yet (false = show class picker).
  bool _classChosen = false;
  bool get classChosen => _classChosen;

  static const _recentWinsLimit = 20;
  List<RecentWin> _recentWins = const [];

  /// The latest tasks worked on or finished, newest first.
  List<RecentWin> get recentWins => _recentWins;

  // --- Weekly stats ---
  int _completedToday = 0;
  int get completedToday => _completedToday;

  List<int> _weeklyXp = List.filled(7, 0);
  int _weekActiveDays = 0;

  /// XP earned on each day of this week, Monday first.
  List<int> get weeklyXp => _weeklyXp;
  int get weekActiveDays => _weekActiveDays;

  /// Initializes the progression system: loads the class choice and XP.
  /// XP counts from the first launch with this feature; tasks done before
  /// it earn nothing.
  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();

    // Load class selection
    final classIndex = prefs.getInt(_rankClassKey);
    if (classIndex != null && classIndex >= 0 && classIndex < RankClass.values.length) {
      _rankClass = RankClass.values[classIndex];
      _classChosen = true;
    }
    _rankGender = RankGender.values.asNameMap()[prefs.getString(_rankGenderKey)]
        ?? RankGender.male;

    await refresh();
  }

  /// Reloads all progression data from the database.
  Future<void> refresh() async {
    _totalXp = await _db.getTotalXp();
    _updateRank();

    _recentWins = await _db.getRecentWins(limit: _recentWinsLimit);

    final monday = _currentMonday();
    final completions = await _db.getCompletionsForWeek(monday);
    _completedToday = completions[DateTime.now().weekday - 1];
    _weeklyXp = await _db.getXpForWeek(monday);
    _weekActiveDays = await _db.getWeekActiveDays(monday);

    notifyListeners();
  }

  Future<int?> takeUncelebratedTier({required bool Function() isVisible}) async {
    final prefs = await SharedPreferences.getInstance();
    if (!isVisible() || _tierIndex <= (prefs.getInt(_celebratedTierKey) ?? 0)) {
      return null;
    }
    final tier = _tierIndex;
    await prefs.setInt(_celebratedTierKey, tier);
    return tier;
  }

  /// Sets the user's chosen class and persists it.
  Future<void> setRankClass(RankClass rankClass) async {
    _rankClass = rankClass;
    _classChosen = true;
    _updateRank();

    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_rankClassKey, rankClass.index);

    notifyListeners();
  }

  /// Sets the gender of the user's character and persists it.
  Future<void> setRankGender(RankGender gender) async {
    _rankGender = gender;
    notifyListeners();

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_rankGenderKey, gender.name);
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

  /// Returns YYYY-MM-DD for the Monday of the current week.
  static String _currentMonday() {
    final now = DateTime.now();
    final monday = now.subtract(Duration(days: now.weekday - 1));
    return '${monday.year.toString().padLeft(4, '0')}-'
        '${monday.month.toString().padLeft(2, '0')}-'
        '${monday.day.toString().padLeft(2, '0')}';
  }
}
