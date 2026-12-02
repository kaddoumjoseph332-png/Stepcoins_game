import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:pedometer/pedometer.dart';
import 'package:permission_handler/permission_handler.dart';

/// Foreground step tracking for Stepcoins.
/// Android's STEP_COUNTER is authoritative but can report batches after a delay.
/// An optional native STEP_DETECTOR channel shows individual steps sooner.
/// Both sensors are reconciled with max(), NEVER added together.
class LiveStepService extends ChangeNotifier {
  static const EventChannel _detectorChannel =
      EventChannel('stepcoins/step_detector');

  StreamSubscription<StepCount>? _counterSubscription;
  StreamSubscription<dynamic>? _detectorSubscription;
  int? _lastRaw;
  int? _baseline;
  int _detectorCount = 0;
  int _counterCount = 0;
  int _steps = 0;
  bool _counterWorking = false;
  bool _detectorWorking = false;
  bool _disposed = false;

  String status = 'Waiting for permission';
  bool running = false;
  int get steps => _steps;

  // Rough stride-based estimate. This is not GPS-measured distance.
  double get distanceKm => _steps * 0.75 / 1000.0;
  double get estimatedKcal => distanceKm * 50;

  Future<void> start() async {
    if (running || _disposed) return;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      status = 'Real step counting requires an Android phone';
      notifyListeners();
      return;
    }
    try {
      final permission = await Permission.activityRecognition.request();
      if (!permission.isGranted) {
        status = permission.isPermanentlyDenied
            ? 'Enable Physical activity permission in Android Settings'
            : 'Allow Physical activity permission to track steps';
        notifyListeners();
        return;
      }

      running = true;
      status = 'Connecting to Android step sensors…';
      notifyListeners();

      // Fast route, if native MainActivity.kt detector channel is installed.
      _detectorSubscription = _detectorChannel.receiveBroadcastStream().listen(
        (dynamic event) {
          if (_disposed) return;
          if (event is num && event.toInt() > 0) {
            _detectorWorking = true;
            _detectorCount += event.toInt();
            _syncCount();
          }
        },
        onError: (Object error) {
          if (_disposed) return;
          _detectorWorking = false;
          status = 'Step counter mode; updates may arrive in batches';
          notifyListeners();
        },
      );

      // Accurate cumulative fallback; Android often batches updates ~10 s.
      _counterSubscription = Pedometer.stepCountStream.listen(
        (StepCount event) {
          if (_disposed) return;
          _counterWorking = true;
          final raw = event.steps;
          if (_baseline == null) {
            // Account for detector steps occurring before the initial reading.
            _baseline = raw - _detectorCount;
          } else if (_lastRaw != null && raw < _lastRaw!) {
            // Counter reset, e.g. after device reboot.
            _baseline = raw - _steps;
          }
          _lastRaw = raw;
          _counterCount = math.max(0, raw - _baseline!);
          _syncCount();
        },
        onError: (Object error) {
          if (_disposed) return;
          _counterWorking = false;
          if (!_detectorWorking) running = false;
          status = 'Step counter unavailable: $error';
          notifyListeners();
        },
      );
    } on PlatformException catch (error) {
      running = false;
      status = 'Step sensor error: ${error.message ?? error.code}';
      notifyListeners();
    } catch (error) {
      running = false;
      status = 'Unable to track steps: $error';
      notifyListeners();
    }
  }

  void _syncCount() {
    final count = math.max(_detectorCount, _counterCount);
    if (count > _steps) {
      _steps = count;
    }
    status = _detectorWorking
        ? 'Live steps • Android step detector active'
        : _counterWorking
            ? 'Tracking steps • Android may batch sensor updates'
            : 'Waiting for sensor data';
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _counterSubscription?.cancel();
    _detectorSubscription?.cancel();
    super.dispose();
  }
}
