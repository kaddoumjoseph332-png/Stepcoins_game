import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';

import 'fitness_history_service.dart';

const _navy = Color(0xFF101E2C);
const _panel = Color(0xFF192A39);
const _mint = Color(0xFFB9F581);
const _muted = Color(0xFF9EADB9);
const _blue = Color(0xFF369BFF);
const _orange = Color(0xFFFFB36B);

/// Displays per-session records and charts from the same local + Firestore
/// history. No additional Firebase queries, writes or packages are needed.
class FitnessHistoryScreen extends StatefulWidget {
  const FitnessHistoryScreen({
    super.key,
    required this.uid,
    required this.recorder,
  });

  final String uid;
  final FitnessHistoryRecorder recorder;

  @override
  State<FitnessHistoryScreen> createState() => _FitnessHistoryScreenState();
}

class _FitnessHistoryScreenState extends State<FitnessHistoryScreen> {
  late final Stream<QuerySnapshot<Map<String, dynamic>>> _cloud =
      FirebaseFirestore.instance
          .collection('users')
          .doc(widget.uid)
          .collection('fitnessHistory')
          .orderBy('startedAt', descending: true)
          .snapshots();

  final TextEditingController _dateController = TextEditingController();
  bool _showProgression = false;
  String _dateSearch = '';
  DateTime? _selectedDate;
  _ProgressRange _range = _ProgressRange.week;

  @override
  void dispose() {
    _dateController.dispose();
    super.dispose();
  }

  List<FitnessHistoryEntry> _mergeEntries(
    QuerySnapshot<Map<String, dynamic>>? snapshot,
  ) {
    final combined = <String, FitnessHistoryEntry>{};
    if (snapshot != null) {
      for (final doc in snapshot.docs) {
        try {
          final entry = FitnessHistoryEntry.fromFirestore(doc.id, doc.data());
          if (entry.steps > 0 && entry.startedAtMs > 0) {
            combined[entry.id] = entry;
          }
        } catch (_) {
          // A malformed older entry must not hide the other sessions.
        }
      }
    }
    for (final entry in widget.recorder.localEntries) {
      if (entry.steps <= 0 || entry.startedAtMs <= 0) continue;
      final remote = combined[entry.id];
      if (remote == null ||
          entry.updatedAtMs >= remote.updatedAtMs ||
          (entry.completed && !remote.completed)) {
        combined[entry.id] = entry;
      }
    }
    return combined.values.toList()
      ..sort((a, b) => b.startedAtMs.compareTo(a.startedAtMs));
  }

  bool _matchesDate(FitnessHistoryEntry entry) {
    final date = entry.startedAt;
    final selected = _selectedDate;
    if (selected != null) {
      return date.year == selected.year &&
          date.month == selected.month &&
          date.day == selected.day;
    }
    final term = _dateSearch.trim().toLowerCase();
    if (term.isEmpty) return true;
    final day = date.day.toString().padLeft(2, '0');
    final month = date.month.toString().padLeft(2, '0');
    final year = date.year.toString();
    final human = '$day/$month/$year';
    final iso = '$year-$month-$day';
    final short = '${date.day}/${date.month}/$year';
    return human.contains(term) ||
        iso.contains(term) ||
        short.contains(term);
  }

  void _clearDate() {
    _dateController.clear();
    setState(() {
      _selectedDate = null;
      _dateSearch = '';
    });
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final date = await showDatePicker(
      context: context,
      initialDate: _selectedDate ?? now,
      firstDate: DateTime(2000),
      lastDate: now,
      helpText: 'SELECT A HISTORY DATE',
      builder: (context, child) => Theme(
        data: Theme.of(context).copyWith(
          colorScheme: const ColorScheme.dark(
            primary: _mint,
            onPrimary: _navy,
            surface: _panel,
            onSurface: Colors.white,
          ),
        ),
        child: child!,
      ),
    );
    if (!mounted || date == null) return;
    _dateController.text =
        '${date.day.toString().padLeft(2, '0')}/'
        '${date.month.toString().padLeft(2, '0')}/${date.year}';
    setState(() {
      _selectedDate = date;
      _dateSearch = _dateController.text;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _navy,
      appBar: AppBar(
        title: const Text(
          'Fitness History',
          style: TextStyle(fontWeight: FontWeight.w800),
        ),
        backgroundColor: _navy,
      ),
      body: AnimatedBuilder(
        animation: widget.recorder,
        builder: (context, _) => StreamBuilder<
            QuerySnapshot<Map<String, dynamic>>>(
          stream: _cloud,
          builder: (context, snapshot) {
            final sessions = _mergeEntries(snapshot.data);
            return Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                  child: Row(
                    children: [
                      Expanded(
                        child: _sectionButton(
                          label: 'History',
                          icon: Icons.history_rounded,
                          selected: !_showProgression,
                          onTap: () => setState(() => _showProgression = false),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: _sectionButton(
                          label: 'Progression',
                          icon: Icons.show_chart_rounded,
                          selected: _showProgression,
                          onTap: () => setState(() => _showProgression = true),
                        ),
                      ),
                    ],
                  ),
                ),
                if (snapshot.hasError)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16, vertical: 5),
                    child: Text(
                      'Cloud history is temporarily unavailable. '
                      'Saved records on this phone are still available.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: _orange, fontSize: 12),
                    ),
                  ),
                Expanded(
                  child: _showProgression
                      ? _progressionView(sessions)
                      : _historyView(sessions),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _sectionButton({
    required String label,
    required IconData icon,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Material(
      color: selected ? _mint : _panel,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 13),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 19, color: selected ? _navy : _muted),
              const SizedBox(width: 7),
              Text(
                label,
                style: TextStyle(
                  color: selected ? _navy : Colors.white,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _historyView(List<FitnessHistoryEntry> sessions) {
    final filtered = sessions.where(_matchesDate).toList();
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _dateController,
                  keyboardType: TextInputType.datetime,
                  style: const TextStyle(color: Colors.white),
                  onChanged: (text) => setState(() {
                    _selectedDate = null;
                    _dateSearch = text;
                  }),
                  decoration: InputDecoration(
                    filled: true,
                    fillColor: _panel,
                    prefixIcon: const Icon(Icons.search, color: _muted),
                    suffixIcon: _dateSearch.isEmpty
                        ? null
                        : IconButton(
                            tooltip: 'Clear date search',
                            icon: const Icon(Icons.close, color: _muted),
                            onPressed: _clearDate,
                          ),
                    hintText: 'Search date: DD/MM/YYYY',
                    hintStyle: const TextStyle(color: _muted, fontSize: 13),
                    contentPadding: const EdgeInsets.symmetric(vertical: 16),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Material(
                color: _panel,
                borderRadius: BorderRadius.circular(14),
                child: IconButton(
                  tooltip: 'Pick a date',
                  onPressed: _pickDate,
                  icon: const Icon(Icons.calendar_month, color: _mint),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 2, 18, 8),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              '${filtered.length} record${filtered.length == 1 ? '' : 's'}',
              style: const TextStyle(color: _muted, fontSize: 12),
            ),
          ),
        ),
        Expanded(
          child: filtered.isEmpty
              ? _historyEmpty(sessions.isEmpty)
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 30),
                  itemCount: filtered.length,
                  itemBuilder: (context, index) =>
                      _sessionCard(filtered[index]),
                ),
        ),
      ],
    );
  }

  Widget _historyEmpty(bool noSessions) {
    final noMatches = !noSessions;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              noMatches ? Icons.event_busy : Icons.history_rounded,
              color: _mint,
              size: 58,
            ),
            const SizedBox(height: 14),
            Text(
              noMatches ? 'No records for this date' : 'No walking history yet',
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w800,
                fontSize: 19,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              noMatches
                  ? 'Try a different date or clear your search.'
                  : 'Your first walking session will appear as soon as '
                      'your phone detects steps. No movement means no record.',
              textAlign: TextAlign.center,
              style: const TextStyle(color: _muted),
            ),
            if (noMatches) ...[
              const SizedBox(height: 14),
              TextButton(
                onPressed: _clearDate,
                child: const Text('Clear search',
                    style: TextStyle(color: _mint)),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _sessionCard(FitnessHistoryEntry entry) {
    final date = entry.startedAt;
    final clock = TimeOfDay.fromDateTime(date).format(context);
    final label = '${date.day}/${date.month}/${date.year} • $clock';
    final live = !entry.completed && entry.id == widget.recorder.activeId;
    return Card(
      color: _panel,
      margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  live ? Icons.directions_walk : Icons.check_circle,
                  color: live ? _mint : _blue,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    label,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Text(
                  live ? 'LIVE' : (entry.completed ? 'SAVED' : 'IN PROGRESS'),
                  style: TextStyle(
                    color: live ? _mint : _muted,
                    fontSize: 10,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ],
            ),
            const Divider(color: Color(0xFF344655), height: 24),
            Row(
              children: [
                _HistoryMetric(
                  label: 'Steps',
                  value: '${entry.steps}',
                  icon: Icons.directions_walk,
                ),
                _HistoryMetric(
                  label: 'Distance',
                  value: '${entry.distanceKm.toStringAsFixed(3)} km',
                  icon: Icons.route,
                ),
                _HistoryMetric(
                  label: 'Burned',
                  value: '${entry.caloriesKcal.toStringAsFixed(1)} kcal',
                  icon: Icons.local_fire_department,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _progressionView(List<FitnessHistoryEntry> sessions) {
    if (sessions.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'Your progression charts will appear after your first '
            'walking record is saved.',
            textAlign: TextAlign.center,
            style: TextStyle(color: _muted, fontSize: 16),
          ),
        ),
      );
    }

    final now = DateTime.now();
    final allTime = _range == _ProgressRange.all;
    final buckets = _buildBuckets(sessions, _range, now);
    final periodDays =
        allTime ? _historyDaySpan(sessions, now) : _range.days;
    final start = DateTime(now.year, now.month, now.day - periodDays + 1);
    final previousStart =
        DateTime(now.year, now.month, now.day - 2 * periodDays + 1);
    final all = _sumSessions(sessions);
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    final current =
        allTime ? all : _sumInPeriod(sessions, start, tomorrow);
    final previous = allTime
        ? _Totals()
        : _sumInPeriod(sessions, previousStart, start);
    final activeDays = sessions
        .where((entry) =>
            !entry.startedAt.isBefore(start) &&
            entry.startedAt.isBefore(tomorrow))
        .map((entry) => _dayKey(entry.startedAt))
        .toSet()
        .length;
    final spanLabel = allTime ? 'across all records' : 'in the last $periodDays days';
    final groupLabel = allTime
        ? (periodDays <= 31
            ? 'day'
            : (periodDays <= 210 ? 'week' : 'month'))
        : (_range == _ProgressRange.quarter ? 'week' : 'day');

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 30),
      children: [
        const Text(
          'Your walking progression',
          style: TextStyle(
            color: Colors.white,
            fontSize: 21,
            fontWeight: FontWeight.w900,
          ),
        ),
        const SizedBox(height: 4),
        const Text(
          'Daily activity from your saved walking records.',
          style: TextStyle(color: _muted, fontSize: 12),
        ),
        const SizedBox(height: 15),
        Container(
          padding: const EdgeInsets.all(15),
          decoration: BoxDecoration(
            color: _panel,
            borderRadius: BorderRadius.circular(18),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'ALL-TIME TOTALS',
                style: TextStyle(
                  color: _muted,
                  letterSpacing: 1.1,
                  fontWeight: FontWeight.w800,
                  fontSize: 11,
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  _HistoryMetric(
                    label: 'Steps',
                    value: _compactNumber(all.steps),
                    icon: Icons.directions_walk,
                  ),
                  _HistoryMetric(
                    label: 'Distance',
                    value: '${all.distanceKm.toStringAsFixed(2)} km',
                    icon: Icons.route,
                  ),
                  _HistoryMetric(
                    label: 'Burned',
                    value: '${all.caloriesKcal.toStringAsFixed(0)} kcal',
                    icon: Icons.local_fire_department,
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                '${sessions.length} walking session${sessions.length == 1 ? '' : 's'} recorded',
                style: const TextStyle(color: _muted, fontSize: 12),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: _ProgressRange.values.map((range) {
            final selected = range == _range;
            return ChoiceChip(
              label: Text(range.label),
              selected: selected,
              onSelected: (_) => setState(() => _range = range),
              backgroundColor: _panel,
              selectedColor: _mint,
              showCheckmark: false,
              side: BorderSide.none,
              labelStyle: TextStyle(
                color: selected ? _navy : Colors.white,
                fontWeight: FontWeight.w800,
              ),
            );
          }).toList(),
        ),
        const SizedBox(height: 12),
        Text(
          '${activeDays} active day${activeDays == 1 ? '' : 's'} '
          '$spanLabel',
          style: const TextStyle(color: _muted, fontSize: 12),
        ),
        const SizedBox(height: 12),
        for (final metric in _ProgressMetric.values) ...[
          _ProgressChartCard(
            metric: metric,
            buckets: buckets,
            currentTotal: current.valueFor(metric),
            previousTotal: previous.valueFor(metric),
            numberOfDays: periodDays,
            groupLabel: groupLabel,
            showComparison: !allTime,
          ),
          const SizedBox(height: 12),
        ],
        const Text(
          'Each day contains the total of all sessions started that day. '
          'The charts include your current live session and update when '
          'new steps are recorded. The 90-day view uses weekly totals; '
          'All time automatically groups by day, week or month. '
          'The other ranges compare with the preceding equal-length period.',
          style: TextStyle(color: _muted, fontSize: 11, height: 1.5),
        ),
      ],
    );
  }
}

class _HistoryMetric extends StatelessWidget {
  const _HistoryMetric({
    required this.label,
    required this.value,
    required this.icon,
  });

  final String label;
  final String value;
  final IconData icon;

  @override
  Widget build(BuildContext context) => Expanded(
        child: Column(
          children: [
            Icon(icon, color: _mint, size: 19),
            const SizedBox(height: 6),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                value,
                maxLines: 1,
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w800,
                  fontSize: 14,
                ),
              ),
            ),
            const SizedBox(height: 3),
            Text(label, style: const TextStyle(color: _muted, fontSize: 11)),
          ],
        ),
      );
}

enum _ProgressRange {
  week(7, '7 days'),
  month(30, '30 days'),
  quarter(90, '90 days'),
  all(0, 'All time');

  const _ProgressRange(this.days, this.label);
  final int days;
  final String label;
}

enum _ProgressMetric { steps, distance, calories }

extension _ProgressMetricInfo on _ProgressMetric {
  String get title => switch (this) {
        _ProgressMetric.steps => 'Steps',
        _ProgressMetric.distance => 'Distance',
        _ProgressMetric.calories => 'Calories burned',
      };

  Color get color => switch (this) {
        _ProgressMetric.steps => _mint,
        _ProgressMetric.distance => _blue,
        _ProgressMetric.calories => _orange,
      };

  IconData get icon => switch (this) {
        _ProgressMetric.steps => Icons.directions_walk,
        _ProgressMetric.distance => Icons.route,
        _ProgressMetric.calories => Icons.local_fire_department,
      };

  String format(double value) => switch (this) {
        _ProgressMetric.steps => '${value.round()} steps',
        _ProgressMetric.distance => '${value.toStringAsFixed(2)} km',
        _ProgressMetric.calories => '${value.toStringAsFixed(1)} kcal',
      };
}

class _Totals {
  int steps = 0;
  double distanceKm = 0;
  double caloriesKcal = 0;

  void add(FitnessHistoryEntry entry) {
    steps += entry.steps;
    distanceKm += entry.distanceKm;
    caloriesKcal += entry.caloriesKcal;
  }

  double valueFor(_ProgressMetric metric) => switch (metric) {
        _ProgressMetric.steps => steps.toDouble(),
        _ProgressMetric.distance => distanceKm,
        _ProgressMetric.calories => caloriesKcal,
      };
}

_Totals _sumSessions(Iterable<FitnessHistoryEntry> entries) {
  final totals = _Totals();
  for (final entry in entries) {
    totals.add(entry);
  }
  return totals;
}

_Totals _sumInPeriod(
  List<FitnessHistoryEntry> entries,
  DateTime fromInclusive,
  DateTime? toExclusive,
) {
  return _sumSessions(entries.where((entry) {
    final date = entry.startedAt;
    return !date.isBefore(fromInclusive) &&
        (toExclusive == null || date.isBefore(toExclusive));
  }));
}

class _ProgressBucket {
  _ProgressBucket(this.label);
  final String label;
  final _Totals totals = _Totals();
}

int _dayKey(DateTime day) =>
    day.year * 10000 + day.month * 100 + day.day;

int _calendarDaysBetween(DateTime start, DateTime end) =>
    DateTime.utc(end.year, end.month, end.day)
        .difference(DateTime.utc(start.year, start.month, start.day))
        .inDays;

int _historyDaySpan(List<FitnessHistoryEntry> entries, DateTime now) {
  final oldest = entries
      .map((entry) => entry.startedAt)
      .reduce((left, right) => left.isBefore(right) ? left : right);
  return math.max(1, _calendarDaysBetween(oldest, now) + 1);
}

List<_ProgressBucket> _buildBuckets(
  List<FitnessHistoryEntry> entries,
  _ProgressRange range,
  DateTime now,
) {
  final allTime = range == _ProgressRange.all;
  final days = allTime ? _historyDaySpan(entries, now) : range.days;
  final first = DateTime(now.year, now.month, now.day - days + 1);
  final monthly = allTime && days > 210;
  final weekly = range == _ProgressRange.quarter ||
      (allTime && days > 31 && !monthly);
  final count = monthly
      ? (now.year - first.year) * 12 + now.month - first.month + 1
      : (weekly ? (days / 7).ceil() : days);
  final buckets = List<_ProgressBucket>.generate(count, (index) {
    if (monthly) {
      final date = DateTime(first.year, first.month + index);
      return _ProgressBucket('${date.month}/${date.year % 100}');
    }
    final date = DateTime(first.year, first.month,
        first.day + (weekly ? index * 7 : index));
    return _ProgressBucket('${date.day}/${date.month}');
  });
  for (final entry in entries) {
    // Compare calendar dates in UTC to avoid DST-based indexing errors.
    final date = entry.startedAt;
    final day = DateTime(date.year, date.month, date.day);
    if (day.isBefore(first) ||
        day.isAfter(DateTime(now.year, now.month, now.day))) {
      continue;
    }
    final daysFromStart = _calendarDaysBetween(first, day);
    final index = monthly
        ? (date.year - first.year) * 12 + date.month - first.month
        : (weekly ? daysFromStart ~/ 7 : daysFromStart);
    if (index >= 0 && index < count) {
      buckets[index].totals.add(entry);
    }
  }
  return buckets;
}

class _ProgressChartCard extends StatelessWidget {
  const _ProgressChartCard({
    required this.metric,
    required this.buckets,
    required this.currentTotal,
    required this.previousTotal,
    required this.numberOfDays,
    required this.groupLabel,
    required this.showComparison,
  });

  final _ProgressMetric metric;
  final List<_ProgressBucket> buckets;
  final double currentTotal;
  final double previousTotal;
  final int numberOfDays;
  final String groupLabel;
  final bool showComparison;

  @override
  Widget build(BuildContext context) {
    final difference = currentTotal - previousTotal;
    final hasPrevious = previousTotal > 0;
    final percent = hasPrevious ? difference / previousTotal * 100 : 0.0;
    final positive = percent >= 0;
    final data = buckets.map((b) => b.totals.valueFor(metric)).toList();
    final best = data.fold<double>(0, math.max);
    final nonZero = data.any((v) => v > 0);
    return Container(
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(
        color: _panel,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(metric.icon, color: metric.color, size: 22),
              const SizedBox(width: 8),
              Text(
                metric.title,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 17,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            metric.format(currentTotal),
            style: TextStyle(
              color: metric.color,
              fontSize: 23,
              fontWeight: FontWeight.w900,
            ),
          ),
          const SizedBox(height: 5),
          Text(
            !showComparison
                ? 'Your activity across all saved records'
                : hasPrevious
                    ? '${positive ? '+' : ''}${percent.toStringAsFixed(1)}% '
                        'vs previous $numberOfDays days'
                    : 'No earlier activity for comparison',
            style: TextStyle(
              color: !showComparison || !hasPrevious
                  ? _muted
                  : (positive ? _mint : _orange),
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 16),
          SizedBox(
            height: 190,
            width: double.infinity,
            child: CustomPaint(
              painter: _BarChartPainter(
                values: data,
                labels: buckets.map((b) => b.label).toList(),
                color: metric.color,
                metric: metric,
              ),
            ),
          ),
          if (!nonZero)
            const Text(
              'No recorded activity during this period.',
              style: TextStyle(color: _muted, fontSize: 12),
            ),
          const SizedBox(height: 7),
          Text(
            'Average per day: ${metric.format(currentTotal / numberOfDays)}'
            '    •    Best $groupLabel: '
            '${metric.format(best)}',
            style: const TextStyle(color: _muted, fontSize: 11),
          ),
        ],
      ),
    );
  }
}

class _BarChartPainter extends CustomPainter {
  const _BarChartPainter({
    required this.values,
    required this.labels,
    required this.color,
    required this.metric,
  });

  final List<double> values;
  final List<String> labels;
  final Color color;
  final _ProgressMetric metric;

  @override
  void paint(Canvas canvas, Size size) {
    if (values.isEmpty || size.width <= 65 || size.height <= 50) return;
    const left = 43.0;
    const top = 12.0;
    final right = size.width - 5;
    final bottom = size.height - 27;
    final width = right - left;
    final height = bottom - top;
    final maximum = values.fold<double>(0, math.max);
    final scaleMax = maximum == 0 ? 1.0 : maximum * 1.15;

    for (var tick = 0; tick <= 2; tick++) {
      final value = scaleMax * tick / 2;
      final y = bottom - height * tick / 2;
      canvas.drawLine(
        Offset(left, y),
        Offset(right, y),
        Paint()
          ..color = const Color(0xFF405264)
          ..strokeWidth = 0.6,
      );
      _drawText(
        canvas,
        _axisNumber(value),
        Offset(0, y - 7),
        const Color(0xFF9EADB9),
        maxWidth: left - 4,
      );
    }

    final slot = width / values.length;
    final barWidth = math.min(20.0, math.max(2.0, slot * 0.62));
    final paint = Paint()..color = color;
    for (var index = 0; index < values.length; index++) {
      final value = math.max(0.0, values[index]);
      if (value == 0) continue;
      final barHeight = height * value / scaleMax;
      final center = left + slot * (index + 0.5);
      final rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(center - barWidth / 2, bottom - barHeight,
            barWidth, barHeight),
        const Radius.circular(3),
      );
      canvas.drawRRect(rect, paint);
    }

    final spacing = values.length <= 7 ? 1 : (values.length <= 14 ? 2 : 6);
    for (var index = 0; index < labels.length; index++) {
      if (index % spacing != 0 && index != labels.length - 1) continue;
      final center = left + slot * (index + 0.5);
      final painter = TextPainter(
        text: TextSpan(
          text: labels[index],
          style: const TextStyle(color: _muted, fontSize: 9),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final x = (center - painter.width / 2)
          .clamp(left, size.width - painter.width);
      painter.paint(canvas, Offset(x.toDouble(), bottom + 6));
    }
  }

  String _axisNumber(double value) {
    if (metric == _ProgressMetric.steps && value >= 1000) {
      return '${(value / 1000).toStringAsFixed(1)}k';
    }
    if (value >= 1000) return value.toStringAsFixed(0);
    if (value >= 10) return value.toStringAsFixed(0);
    if (value == 0) return '0';
    return value.toStringAsFixed(value < 0.1 ? 2 : 1);
  }

  void _drawText(
    Canvas canvas,
    String text,
    Offset offset,
    Color textColor, {
    required double maxWidth,
  }) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(color: textColor, fontSize: 10),
      ),
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: maxWidth);
    painter.paint(canvas, offset);
  }

  @override
  bool shouldRepaint(covariant _BarChartPainter oldDelegate) =>
      oldDelegate.values != values ||
      oldDelegate.labels != labels ||
      oldDelegate.color != color ||
      oldDelegate.metric != metric;
}

String _compactNumber(int value) {
  if (value >= 1000000) return '${(value / 1000000).toStringAsFixed(2)}M';
  if (value >= 10000) return '${(value / 1000).toStringAsFixed(1)}k';
  return value.toString();
}
