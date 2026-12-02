import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// One walking session, updated as real steps arrive. No steps = no session.
class FitnessHistoryEntry {
  const FitnessHistoryEntry({
    required this.id,
    required this.startedAtMs,
    required this.updatedAtMs,
    required this.steps,
    required this.distanceKm,
    required this.caloriesKcal,
    required this.completed,
  });

  final String id;
  final int startedAtMs;
  final int updatedAtMs;
  final int steps;
  final double distanceKm;
  final double caloriesKcal;
  final bool completed;

  DateTime get startedAt =>
      DateTime.fromMillisecondsSinceEpoch(startedAtMs);
  DateTime get updatedAt =>
      DateTime.fromMillisecondsSinceEpoch(updatedAtMs);

  FitnessHistoryEntry update({
    required int steps,
    required double distanceKm,
    required double caloriesKcal,
    required bool completed,
    required int updatedAtMs,
  }) => FitnessHistoryEntry(
    id: id,
    startedAtMs: startedAtMs,
    updatedAtMs: updatedAtMs,
    steps: steps,
    distanceKm: distanceKm,
    caloriesKcal: caloriesKcal,
    completed: completed,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'startedAtMs': startedAtMs,
    'updatedAtMs': updatedAtMs,
    'steps': steps,
    'distanceKm': distanceKm,
    'caloriesKcal': caloriesKcal,
    'completed': completed,
  };

  factory FitnessHistoryEntry.fromJson(Map<String, dynamic> json) =>
      FitnessHistoryEntry(
        id: (json['id'] ?? '').toString(),
        startedAtMs: (json['startedAtMs'] as num).toInt(),
        updatedAtMs: (json['updatedAtMs'] as num).toInt(),
        steps: (json['steps'] as num).toInt(),
        distanceKm: (json['distanceKm'] as num).toDouble(),
        caloriesKcal: (json['caloriesKcal'] as num).toDouble(),
        completed: json['completed'] == true,
      );

  Map<String, dynamic> toFirestore() => {
    'startedAt': Timestamp.fromMillisecondsSinceEpoch(startedAtMs),
    'updatedAt': Timestamp.fromMillisecondsSinceEpoch(updatedAtMs),
    'steps': steps,
    'distanceKm': distanceKm,
    'caloriesKcal': caloriesKcal,
    'status': completed ? 'completed' : 'active',
  };

  factory FitnessHistoryEntry.fromFirestore(
    String id,
    Map<String, dynamic> data,
  ) {
    final startedAt = data['startedAt'];
    final updatedAt = data['updatedAt'];
    return FitnessHistoryEntry(
      id: id,
      startedAtMs: startedAt is Timestamp
          ? startedAt.millisecondsSinceEpoch
          : 0,
      updatedAtMs: updatedAt is Timestamp
          ? updatedAt.millisecondsSinceEpoch
          : 0,
      steps: (data['steps'] as num?)?.toInt() ?? 0,
      distanceKm: (data['distanceKm'] as num?)?.toDouble() ?? 0,
      caloriesKcal: (data['caloriesKcal'] as num?)?.toDouble() ?? 0,
      completed: data['status'] == 'completed',
    );
  }
}


class FitnessHistoryRecorder extends ChangeNotifier {
  FitnessHistoryRecorder({required this.uid});

  final String uid;
  final SharedPreferencesAsync _prefs = SharedPreferencesAsync();
  final Map<String, FitnessHistoryEntry> _entries = {};
  final Set<String> _dirty = {};
  final Map<String, int> _revisions = {};

  String? _activeId;
  bool _initialized = false;
  bool _closed = false;
  bool _cloudBusy = false;
  int _stepsBeforeInit = 0;
  double _kmBeforeInit = 0;
  double _kcalBeforeInit = 0;
  DateTime? _lastCloudStart;
  Timer? _cloudTimer;
  Timer? _retryTimer;
  Future<void> _localChain = Future<void>.value();

  String get _storageKey => 'stepcoins_fitness_history_v1_$uid';
  CollectionReference<Map<String, dynamic>> get _cloud => FirebaseFirestore
      .instance.collection('users').doc(uid).collection('fitnessHistory');

  bool get isInitialized => _initialized;
  String? get activeId => _activeId;
  List<FitnessHistoryEntry> get localEntries =>
      _entries.values.where((e) => e.steps > 0).toList(growable: false);

  Future<void> initialize() async {
    if (_initialized || _closed) return;
    try {
      final saved = await _prefs.getString(_storageKey);
      if (saved != null) {
        final json = jsonDecode(saved) as Map<String, dynamic>;
        final rawEntries = json['entries'];
        if (rawEntries is List) {
          for (final item in rawEntries) {
            try {
              final entry = FitnessHistoryEntry.fromJson(
                  Map<String, dynamic>.from(item as Map));
              if (entry.id.isNotEmpty && entry.steps > 0) {
                _entries[entry.id] = entry;
              }
            } catch (_) {
              // Ignore an individually malformed cached session.
            }
          }
        }
        final rawDirty = json['dirty'];
        if (rawDirty is List) {
          _dirty.addAll(rawDirty.whereType<String>());
          _dirty.removeWhere((id) => !_entries.containsKey(id));
        }
      }
    } catch (error) {
      debugPrint('Unable to recover local fitness history: $error');
    }

    // Previous process ended without a reliable close callback. The last
    // telemetry timestamp is used as the session's end, not today's reopen.
    if (_closed) return;
    for (final entry in _entries.values.toList()) {
      if (!entry.completed) {
        _entries[entry.id] = entry.update(
          steps: entry.steps,
          distanceKm: entry.distanceKm,
          caloriesKcal: entry.caloriesKcal,
          completed: true,
          updatedAtMs: entry.updatedAtMs,
        );
        _markDirty(entry.id);
      }
    }
    _activeId = null;
    _initialized = true;
    _persistLocal();
    notifyListeners();

    // Periodically retry a remote write that failed while offline.
    _retryTimer = Timer.periodic(const Duration(seconds: 45), (_) {
      if (_dirty.isNotEmpty) unawaited(flush());
    });
    if (_dirty.isNotEmpty) unawaited(flush());
    if (_stepsBeforeInit > 0) {
      record(
        steps: _stepsBeforeInit,
        distanceKm: _kmBeforeInit,
        caloriesKcal: _kcalBeforeInit,
      );
    }
  }

  
  void record({
    required int steps,
    required double distanceKm,
    required double caloriesKcal,
  }) {
    if (_closed || steps <= 0) return;
    if (!_initialized) {
      if (steps >= _stepsBeforeInit) {
        _stepsBeforeInit = steps;
        _kmBeforeInit = distanceKm;
        _kcalBeforeInit = caloriesKcal;
      }
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final firstStep = _activeId == null;
    if (firstStep) {
      _activeId = _cloud.doc().id;
      _entries[_activeId!] = FitnessHistoryEntry(
        id: _activeId!,
        startedAtMs: nowMs,
        updatedAtMs: nowMs,
        steps: steps,
        distanceKm: distanceKm,
        caloriesKcal: caloriesKcal,
        completed: false,
      );
    } else {
      final current = _entries[_activeId!]!;
      // Do not write an unchanged reading; allow any derived metric to change.
      if (steps <= current.steps &&
          (distanceKm - current.distanceKm).abs() < 0.0000001 &&
          (caloriesKcal - current.caloriesKcal).abs() < 0.0000001) {
        return;
      }
      _entries[_activeId!] = current.update(
        steps: steps < current.steps ? current.steps : steps,
        distanceKm: distanceKm < current.distanceKm
            ? current.distanceKm
            : distanceKm,
        caloriesKcal: caloriesKcal < current.caloriesKcal
            ? current.caloriesKcal
            : caloriesKcal,
        completed: false,
        updatedAtMs: nowMs,
      );
    }
    _markDirty(_activeId!);
    _persistLocal(); // Save the latest metrics immediately on each update.
    notifyListeners();
    if (firstStep) {
      unawaited(flush());
    } else {
      _scheduleCloudSync();
    }
  }

  void _markDirty(String id) {
    _dirty.add(id);
    _revisions[id] = (_revisions[id] ?? 0) + 1;
  }

  void _persistLocal() {
    // Serialize writes in order so an older event cannot overwrite a newer
    // entry even when Android performs the storage calls asynchronously.
    final encoded = jsonEncode({
      'entries': _entries.values.map((entry) => entry.toJson()).toList(),
      'dirty': _dirty.toList(),
    });
    _localChain = _localChain.then((_) async {
      await _prefs.setString(_storageKey, encoded);
    }).catchError((Object error) {
      debugPrint('Could not save fitness history locally: $error');
    });
  }

  void _scheduleCloudSync() {
    if (_cloudTimer != null || _closed) return;
    final last = _lastCloudStart;
    final elapsed = last == null
        ? const Duration(seconds: 15)
        : DateTime.now().difference(last);
    final wait = elapsed >= const Duration(seconds: 15)
        ? Duration.zero
        : const Duration(seconds: 15) - elapsed;
    _cloudTimer = Timer(wait, () {
      _cloudTimer = null;
      unawaited(flush());
    });
  }

  /// Sends only dirty session snapshots. On Firebase errors, local snapshots
  /// remain available and will be retried later or on the next app launch.
  Future<void> flush() async {
    if (!_initialized || _cloudBusy) return;
    _cloudTimer?.cancel();
    _cloudTimer = null;
    _cloudBusy = true;
    _lastCloudStart = DateTime.now();
    try {
      // At most one write per dirty session in a flush. Otherwise a long
      // walking session could repeatedly rewrite its document on each step.
      for (final id in _dirty.toList()) {
        final entry = _entries[id];
        if (entry == null) {
          _dirty.remove(id);
          continue;
        }
        final revision = _revisions[id] ?? 0;
        try {
          await _cloud.doc(id).set(entry.toFirestore());
        } catch (error) {
          debugPrint('Fitness history Firestore sync pending: $error');
          break;
        }
        // A fresh reading may have arrived during the network request.
        // Never clear dirty status for that newer version.
        if ((_revisions[id] ?? 0) == revision) {
          _dirty.remove(id);
          _persistLocal();
        }
      }
    } finally {
      _cloudBusy = false;
    }
    if (_dirty.isNotEmpty && !_closed) _scheduleCloudSync();
  }

  /// Finishes the current active session. A zero-step session doesn't exist,
  /// so it never produces a history record.
  Future<void> finish() async {
    if (_closed) return;
    _closed = true;
    _cloudTimer?.cancel();
    _retryTimer?.cancel();
    final id = _activeId;
    if (id != null && _entries.containsKey(id)) {
      final entry = _entries[id]!;
      _entries[id] = entry.update(
        steps: entry.steps,
        distanceKm: entry.distanceKm,
        caloriesKcal: entry.caloriesKcal,
        completed: true,
        updatedAtMs: entry.updatedAtMs,
      );
      _activeId = null;
      _markDirty(id);
      _persistLocal();
    }
    await _localChain;
    // Do not block sign-out indefinitely on a weak or absent connection.
    await flush().timeout(const Duration(seconds: 3), onTimeout: () {});
  }

  @override
  void dispose() {
    _cloudTimer?.cancel();
    _retryTimer?.cancel();
    super.dispose();
  }
}
