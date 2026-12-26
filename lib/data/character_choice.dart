import 'dart:math' show max;

import 'package:shared_preferences/shared_preferences.dart';

import 'xp_config.dart';

/// The character the user picked for the Stats tab, for example a female Mage.
class CharacterChoice {
  const CharacterChoice({
    required this.rankClass,
    required this.gender,
    required this.updatedAt,
  });

  final RankClass rankClass;
  final RankGender gender;

  /// When the user saved this choice, in epoch milliseconds. 0 for a choice
  /// saved by app version 1.5.2, which stored no time.
  final int updatedAt;

  static const _rankClassKey = 'progression_rank_class';
  static const _genderKey = 'progression_rank_gender';
  static const _updatedAtKey = 'progression_character_updated_at';

  /// Reads the choice saved on this device, or null if there is none.
  static Future<CharacterChoice?> load() async {
    final prefs = await SharedPreferences.getInstance();
    final classIndex = prefs.getInt(_rankClassKey);
    if (classIndex == null ||
        classIndex < 0 ||
        classIndex >= RankClass.values.length) {
      return null;
    }
    return CharacterChoice(
      rankClass: RankClass.values[classIndex],
      gender: RankGender.values.asNameMap()[prefs.getString(_genderKey)] ??
          RankGender.male,
      updatedAt: prefs.getInt(_updatedAtKey) ?? 0,
    );
  }

  /// Creates the user's new choice, dated after the one saved on this device.
  ///
  /// That one may come from a device whose clock runs ahead of this one's. A
  /// plain current time could then be older, and sync would undo the change.
  static Future<CharacterChoice> create(
      RankClass rankClass, RankGender gender) async {
    final previous = await load();
    return CharacterChoice(
      rankClass: rankClass,
      gender: gender,
      updatedAt: max(DateTime.now().millisecondsSinceEpoch,
          (previous?.updatedAt ?? 0) + 1),
    );
  }

  /// Saves this choice on this device.
  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await Future.wait([
      prefs.setInt(_rankClassKey, rankClass.index),
      prefs.setString(_genderKey, gender.name),
      prefs.setInt(_updatedAtKey, updatedAt),
    ]);
  }

  /// Whether [other] is the same class and gender, whenever it was saved.
  bool isSameCharacter(CharacterChoice? other) =>
      other != null && other.rankClass == rankClass && other.gender == gender;
}
