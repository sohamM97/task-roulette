import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../data/xp_config.dart';
import '../providers/progression_provider.dart';
import '../providers/theme_provider.dart';
import '../utils/display_utils.dart' show dateKeyFor;

class StatsScreen extends StatefulWidget {
  const StatsScreen({super.key});

  @override
  State<StatsScreen> createState() => StatsScreenState();
}

class StatsScreenState extends State<StatsScreen>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  bool _offeredClassPicker = false;
  int? _celebratedTier;

  Future<void> onVisit({required bool Function() isVisible}) async {
    final provider = context.read<ProgressionProvider>();
    await provider.refresh();
    if (!mounted || !isVisible()) return;

    final tier = await provider.takeUncelebratedTier(
      isVisible: () => mounted && isVisible(),
    );
    if (!mounted || !isVisible()) return;
    setState(() => _celebratedTier = tier);

    if (_offeredClassPicker) return;
    _offeredClassPicker = true;
    if (!context.read<ProgressionProvider>().classChosen) {
      _showClassPicker();
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Stats'),
        actions: [
          Consumer<ProgressionProvider>(
            builder: (context, provider, _) => IconButton(
              icon: ImageIcon(
                AssetImage(RankConfig.changeIconAsset(provider.rankClass)),
                // The default 24 makes the symbol inside the arrows too small
                // to read.
                size: 36,
              ),
              // Keeps the button at the standard 48 px with the larger icon.
              padding: const EdgeInsets.all(6),
              tooltip: 'Change character',
              onPressed: _showClassPicker,
            ),
          ),
          Consumer<ThemeProvider>(
            builder: (context, themeProvider, _) {
              return IconButton(
                icon: Icon(themeProvider.icon),
                onPressed: themeProvider.toggle,
                tooltip: 'Toggle theme',
              );
            },
          ),
        ],
      ),
      body: Consumer<ProgressionProvider>(
        builder: (context, provider, _) {
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (_celebratedTier == provider.tierIndex) ...[
                _NewRankCard(
                  provider: provider,
                  onClose: () => setState(() => _celebratedTier = null),
                ),
                const SizedBox(height: 16),
              ],
              _RankCard(provider: provider),
              const SizedBox(height: 16),
              _WeeklyActivityCard(
                // Keeps the week being shown when the new-rank card above is
                // closed, which moves this card up in the list.
                key: const ValueKey('weekly_activity_card'),
                provider: provider,
              ),
              if (provider.recentWins.isNotEmpty ||
                  provider.recentlyStarted.isNotEmpty) ...[
                const SizedBox(height: 16),
                _RecentTasks(
                  wins: provider.recentWins,
                  started: provider.recentlyStarted,
                ),
              ],
            ],
          );
        },
      ),
    );
  }

  void _showClassPicker() {
    showModalBottomSheet<void>(
      context: context,
      // Lets the sheet grow past 9/16 of the window, so all classes fit.
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => const _ClassPickerSheet(),
    );
  }
}

/// Congratulates the user on reaching their current rank, with a close button
/// that calls [onClose].
class _NewRankCard extends StatelessWidget {
  const _NewRankCard({required this.provider, required this.onClose});
  final ProgressionProvider provider;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Card(
      color: colorScheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
        child: Row(
          children: [
            _RankCharacter(
              rankClass: provider.rankClass,
              gender: provider.rankGender,
              tierIndex: provider.tierIndex,
              height: 56,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                'Congratulations! You reached '
                'Level ${provider.tierIndex + 1}: ${provider.rankTitle}!',
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  color: colorScheme.onPrimaryContainer,
                ),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.close),
              color: colorScheme.onPrimaryContainer,
              tooltip: 'Close',
              onPressed: onClose,
            ),
          ],
        ),
      ),
    );
  }
}

// --- Rank Card ---

class _RankCard extends StatelessWidget {
  const _RankCard({required this.provider});
  final ProgressionProvider provider;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final nextMin = provider.nextMin;
    final isMaxRank = nextMin == null;

    return Card(
      color: colorScheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          children: [
            _RankCharacter(
              rankClass: provider.rankClass,
              gender: provider.rankGender,
              tierIndex: provider.tierIndex,
              height: 120,
            ),
            const SizedBox(height: 8),
            Text(
              // Tiers are numbered from 0, levels from 1.
              'Level ${provider.tierIndex + 1}',
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                color: colorScheme.onPrimaryContainer.withValues(alpha: 0.7),
              ),
            ),
            Text(
              provider.rankTitle,
              style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                color: colorScheme.onPrimaryContainer,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '${provider.totalXp} XP',
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                color: colorScheme.onPrimaryContainer.withValues(alpha: 0.7),
              ),
            ),
            const SizedBox(height: 16),
            // Progress bar to next rank
            if (!isMaxRank) ...[
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: LinearProgressIndicator(
                  value: provider.rankProgress,
                  minHeight: 12,
                  backgroundColor: colorScheme.onPrimaryContainer.withValues(alpha: 0.15),
                  valueColor: AlwaysStoppedAnimation<Color>(
                    colorScheme.onPrimaryContainer.withValues(alpha: 0.6),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '${provider.totalXp - provider.currentMin} / ${nextMin - provider.currentMin} XP to next rank',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: colorScheme.onPrimaryContainer.withValues(alpha: 0.6),
                ),
              ),
            ] else
              Text(
                'Max rank reached!',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onPrimaryContainer.withValues(alpha: 0.7),
                  fontStyle: FontStyle.italic,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// The character drawn for one rank of a class. Hidden from screen readers,
/// since the rank or class title is always shown beside it.
class _RankCharacter extends StatelessWidget {
  const _RankCharacter({
    required this.rankClass,
    required this.gender,
    required this.tierIndex,
    required this.height,
  });

  final RankClass rankClass;
  final RankGender gender;
  final int tierIndex;
  final double height;

  @override
  Widget build(BuildContext context) {
    return Image.asset(
      RankConfig.characterAsset(rankClass, gender, tierIndex),
      height: height,
      // The images are 432x460. A fixed width keeps the layout still while
      // one loads.
      width: height * 432 / 460,
      filterQuality: FilterQuality.medium,
      gaplessPlayback: true,
      excludeFromSemantics: true,
    );
  }
}

// --- Weekly Activity Card ---

/// Charts the XP of one week at a time. A swipe on the chart or the arrows
/// beside the title move to an earlier or later week.
class _WeeklyActivityCard extends StatefulWidget {
  const _WeeklyActivityCard({super.key, required this.provider});
  final ProgressionProvider provider;

  @override
  State<_WeeklyActivityCard> createState() => _WeeklyActivityCardState();
}

class _WeeklyActivityCardState extends State<_WeeklyActivityCard> {
  final _pageController = PageController();

  /// The week being shown, counted back from this week, which is 0.
  int _weeksAgo = 0;

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  void _slideTo(int weeksAgo) {
    _pageController.animateToPage(
      weeksAgo,
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeInOut,
    );
  }

  /// "This Week", "Last Week", or dates such as "Dec 14 – Dec 20", followed by
  /// the year when the week ended in an earlier one.
  String _title(BuildContext context, int weeksAgo, DateTime monday) {
    if (weeksAgo == 0) return 'This Week';
    if (weeksAgo == 1) return 'Last Week';
    final sunday = DateTime(monday.year, monday.month, monday.day + 6);
    final localizations = MaterialLocalizations.of(context);
    final dates = '${localizations.formatShortMonthDay(monday)} – '
        '${localizations.formatShortMonthDay(sunday)}';
    return sunday.year == DateTime.now().year
        ? dates
        : '$dates, ${sunday.year}';
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final weeks = widget.provider.weeks;
    // A sync or an undo can remove the week being shown.
    final weeksAgo = math.min(_weeksAgo, weeks.length - 1);
    final week = weeks[weeksAgo];
    final isThisWeek = weeksAgo == 0;
    final hasPastWeeks = weeks.length > 1;
    final activeDays =
        'Active ${week.activeDays} ${week.activeDays == 1 ? 'day' : 'days'}'
        '${isThisWeek ? ' this week' : ''}';

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _title(context, weeksAgo, week.monday),
                        style: textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        isThisWeek
                            ? '${widget.provider.completedToday} completed today'
                            : '${week.dailyXp.fold(0, (a, b) => a + b)} XP earned',
                        style: textTheme.bodyMedium,
                      ),
                      // An empty line keeps the card's height the same when
                      // sliding to a week without XP.
                      if (week.activeDays > 0 || hasPastWeeks)
                        Text(
                          week.activeDays > 0 ? activeDays : '',
                          style: textTheme.bodySmall?.copyWith(
                            color:
                                Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
                if (hasPastWeeks) ...[
                  IconButton(
                    icon: const Icon(Icons.chevron_left),
                    tooltip: 'Previous week',
                    onPressed: weeksAgo < weeks.length - 1
                        ? () => _slideTo(weeksAgo + 1)
                        : null,
                  ),
                  IconButton(
                    icon: const Icon(Icons.chevron_right),
                    tooltip: 'Next week',
                    onPressed:
                        isThisWeek ? null : () => _slideTo(weeksAgo - 1),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 16),
            SizedBox(
              height: 120,
              child: PageView.builder(
                key: const ValueKey('weekly_chart'),
                controller: _pageController,
                // Puts earlier weeks to the left of later ones.
                reverse: true,
                itemCount: weeks.length,
                onPageChanged: (page) => setState(() => _weeksAgo = page),
                itemBuilder: (context, page) => _WeekBars(
                  dailyXp: weeks[page].dailyXp,
                  // 0 is Monday.
                  today: page == 0 ? DateTime.now().weekday - 1 : null,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A bar for each day of a week, Monday first, with the day's XP above it.
/// The bar at index [today] is highlighted; it is null for a past week.
class _WeekBars extends StatelessWidget {
  const _WeekBars({required this.dailyXp, required this.today});
  final List<int> dailyXp;
  final int? today;

  static const _dayLabels = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final maxCount = dailyXp.fold(0, (a, b) => a > b ? a : b);

    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: List.generate(7, (i) {
        final count = dailyXp[i];
        final fraction = maxCount > 0 ? count / maxCount : 0.0;
        final isToday = i == today;

        return Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (count > 0)
                  Text(
                    '$count',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      fontWeight: isToday ? FontWeight.bold : null,
                    ),
                  ),
                const SizedBox(height: 4),
                Flexible(
                  child: FractionallySizedBox(
                    heightFactor: fraction > 0 ? fraction.clamp(0.05, 1.0) : 0.05,
                    child: Container(
                      decoration: BoxDecoration(
                        color: isToday
                            ? colorScheme.primary
                            : count > 0
                                ? colorScheme.primary.withValues(alpha: 0.5)
                                : colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    isToday ? 'Today' : _dayLabels[i],
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      fontWeight: isToday ? FontWeight.bold : null,
                      color: isToday ? colorScheme.primary : null,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      }),
    );
  }
}

// --- Recent Wins and Recently Started Cards ---

/// One row of a [_RecentTasksCard]. [action] is "Finished", "Worked on" or
/// "Started". [date] is in YYYY-MM-DD format.
typedef _RecentTask = ({
  IconData icon,
  String taskName,
  String action,
  int xp,
  String date,
});

/// Shows the "Recent wins" and "Recently started" cards side by side, or only
/// one of them when the other has no tasks.
class _RecentTasks extends StatelessWidget {
  const _RecentTasks({required this.wins, required this.started});
  final List<RecentWin> wins;
  final List<RecentStart> started;

  /// Below this width, two cards side by side use compact rows.
  static const _fullRowsMinWidth = 600.0;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        if (started.isEmpty) return _winsCard(context, compact: false);
        if (wins.isEmpty) return _startedCard(context, compact: false);
        final compact = constraints.maxWidth < _fullRowsMinWidth;
        // Gives both cards the height of the taller one.
        return IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: _winsCard(context, compact: compact)),
              Expanded(child: _startedCard(context, compact: compact)),
            ],
          ),
        );
      },
    );
  }

  Widget _winsCard(BuildContext context, {required bool compact}) {
    return _RecentTasksCard(
      title: 'Recent wins',
      listKey: const ValueKey('recent_wins_list'),
      accentColor: Theme.of(context).colorScheme.primary,
      compact: compact,
      tasks: [
        for (final win in wins)
          (
            icon: win.finished ? Icons.check_circle : Icons.today,
            taskName: win.taskName,
            action: win.finished ? 'Finished' : 'Worked on',
            xp: win.xp,
            date: win.date,
          ),
      ],
    );
  }

  Widget _startedCard(BuildContext context, {required bool compact}) {
    return _RecentTasksCard(
      title: 'Recently started',
      listKey: const ValueKey('recently_started_list'),
      // The colour and icon that mark in-progress tasks on the other tabs.
      accentColor: Theme.of(context).colorScheme.tertiary,
      compact: compact,
      tasks: [
        for (final start in started)
          (
            icon: Icons.play_circle_filled,
            taskName: start.taskName,
            action: 'Started',
            xp: start.xp,
            date: start.date,
          ),
      ],
    );
  }
}

/// Lists [tasks] with the XP each earned, drawing icons and XP in
/// [accentColor]. The list scrolls inside the card, so a long one does not
/// stretch the page. With [compact], the XP goes on the second line of a row
/// and the icon alone shows the action, which leaves room for the task name.
class _RecentTasksCard extends StatefulWidget {
  const _RecentTasksCard({
    required this.title,
    required this.listKey,
    required this.accentColor,
    required this.compact,
    required this.tasks,
  });
  final String title;
  final Key listKey;
  final Color accentColor;
  final bool compact;
  final List<_RecentTask> tasks;

  @override
  State<_RecentTasksCard> createState() => _RecentTasksCardState();
}

class _RecentTasksCardState extends State<_RecentTasksCard> {
  /// About three rows; the cut-off row at the bottom hints at more below.
  static const _maxListHeight = 160.0;

  final _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  /// The day of a row: "Today", "Yesterday", or a date such as "Jan 5".
  String _dayLabel(BuildContext context, String date) {
    final now = DateTime.now();
    if (date == dateKeyFor(now)) return 'Today';
    if (date == dateKeyFor(DateTime(now.year, now.month, now.day - 1))) {
      return 'Yesterday';
    }
    return MaterialLocalizations.of(context)
        .formatShortMonthDay(DateTime.parse(date));
  }

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: EdgeInsets.all(widget.compact ? 12 : 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _fitInCompact(
              Text(
                widget.title,
                style: (widget.compact
                        ? Theme.of(context).textTheme.titleSmall
                        : Theme.of(context).textTheme.titleMedium)
                    ?.copyWith(fontWeight: FontWeight.bold),
              ),
            ),
            const SizedBox(height: 12),
            ConstrainedBox(
              key: widget.listKey,
              constraints: const BoxConstraints(maxHeight: _maxListHeight),
              child: Scrollbar(
                controller: _scrollController,
                thumbVisibility: true,
                // A ListView would throw here: it does not support the
                // IntrinsicHeight that _RecentTasks wraps two cards in.
                child: SingleChildScrollView(
                  controller: _scrollController,
                  // Keeps the XP amounts clear of the scrollbar.
                  padding: EdgeInsets.only(right: widget.compact ? 8 : 12),
                  child: Column(
                    spacing: 12,
                    children: [
                      for (final task in widget.tasks) _buildRow(context, task),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// In a compact card, keeps [text] on one line by shrinking it if needed.
  Widget _fitInCompact(Widget text) {
    if (!widget.compact) return text;
    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerLeft,
      child: text,
    );
  }

  Widget _buildRow(BuildContext context, _RecentTask task) {
    final textTheme = Theme.of(context).textTheme;
    final compact = widget.compact;
    final day = _dayLabel(context, task.date);
    final xpStyle =
        textTheme.labelMedium?.copyWith(color: widget.accentColor);
    return Row(
      children: [
        Icon(
          task.icon,
          size: compact ? 18 : 20,
          color: widget.accentColor,
          semanticLabel: compact ? task.action : null,
        ),
        SizedBox(width: compact ? 6 : 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                task.taskName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.bodyMedium,
              ),
              _fitInCompact(
                Text.rich(
                  TextSpan(
                    text: compact ? '$day · ' : '${task.action} · $day',
                    children: [
                      if (compact)
                        TextSpan(text: '+${task.xp} XP', style: xpStyle),
                    ],
                  ),
                  style: textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
        if (!compact) ...[
          const SizedBox(width: 12),
          Text('+${task.xp} XP', style: xpStyle),
        ],
      ],
    );
  }
}

// --- Class Picker Bottom Sheet ---

/// Lets the user pick a class and gender. Taps only change the selection
/// shown in the sheet; Save applies it. Closing the sheet discards it.
class _ClassPickerSheet extends StatefulWidget {
  const _ClassPickerSheet();

  @override
  State<_ClassPickerSheet> createState() => _ClassPickerSheetState();
}

class _ClassPickerSheetState extends State<_ClassPickerSheet> {
  static const _classes = [
    (
      rankClass: RankClass.warrior,
      title: 'Warrior',
      description: 'Charges at the hardest task first and never backs down.',
    ),
    (
      rankClass: RankClass.adventurer,
      title: 'Adventurer',
      description: 'Follows curiosity down every trail and always finds a way.',
    ),
    (
      rankClass: RankClass.mage,
      title: 'Mage',
      description: 'Studies every puzzle, then makes the hard parts look like magic.',
    ),
  ];

  late RankClass _selectedClass;
  late RankGender _selectedGender;

  @override
  void initState() {
    super.initState();
    final provider = context.read<ProgressionProvider>();
    _selectedClass = provider.rankClass;
    _selectedGender = provider.rankGender;
  }

  void _save() {
    context
        .read<ProgressionProvider>()
        .setCharacter(_selectedClass, _selectedGender);
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(24, 24, 24, 0),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Choose Your Character',
                    style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Your character gains gear and powers as you earn XP. You can change it anytime.',
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 16),
                  SegmentedButton<RankGender>(
                    segments: const [
                      ButtonSegment(value: RankGender.male, label: Text('Male')),
                      ButtonSegment(value: RankGender.female, label: Text('Female')),
                    ],
                    selected: {_selectedGender},
                    onSelectionChanged: (selected) =>
                        setState(() => _selectedGender = selected.first),
                  ),
                  for (final option in _classes) ...[
                    const SizedBox(height: 12),
                    _ClassOption(
                      rankClass: option.rankClass,
                      gender: _selectedGender,
                      title: option.title,
                      description: option.description,
                      isSelected: option.rankClass == _selectedClass,
                      onTap: () =>
                          setState(() => _selectedClass = option.rankClass),
                    ),
                  ],
                ],
              ),
            ),
          ),
          // Outside the scroll view, so Save is visible in a short window.
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _save,
                child: const Text('Save'),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ClassOption extends StatelessWidget {
  const _ClassOption({
    required this.rankClass,
    required this.gender,
    required this.title,
    required this.description,
    required this.isSelected,
    required this.onTap,
  });

  /// The first rank whose character shows the class's full outfit.
  static const _previewTier = 3;

  final RankClass rankClass;
  final RankGender gender;
  final String title;
  final String description;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Card(
      color: isSelected ? colorScheme.primaryContainer : null,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              _RankCharacter(
                rankClass: rankClass,
                gender: gender,
                tierIndex: _previewTier,
                height: 72,
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.bold,
                        color: isSelected ? colorScheme.onPrimaryContainer : null,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      description,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: isSelected
                            ? colorScheme.onPrimaryContainer.withValues(alpha: 0.7)
                            : colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (isSelected)
                Icon(Icons.check_circle, color: colorScheme.onPrimaryContainer),
            ],
          ),
        ),
      ),
    );
  }
}
