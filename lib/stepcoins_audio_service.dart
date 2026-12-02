import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

class StepcoinsAudioService {
  static const String _musicAsset = 'audio/stepcoins_walk_loop.wav';
  static const String _tapAsset = 'audio/stepcoins_tap.wav';

  final AudioPlayer _musicPlayer = AudioPlayer();
  final List<AudioPlayer> _tapPlayers = [AudioPlayer(), AudioPlayer()];
  final Map<int, _PointerStart> _pointerStarts = {};

  AudioContext _mixingContext({required bool effect}) => AudioContext(
    android: AudioContextAndroid(
      audioFocus: AndroidAudioFocus.none,
      usageType: AndroidUsageType.game,
      contentType: effect
          ? AndroidContentType.sonification
          : AndroidContentType.music,
    ),
    iOS: AudioContextIOS(category: AVAudioSessionCategory.ambient),
  );

  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _profile;
  StreamSubscription<void>? _musicCompletion;
  StreamSubscription<PlayerState>? _musicStateChanges;
  Timer? _musicHealthCheck;
  Future<void>? _audioConfigured;
  Future<void>? _musicTask;
  bool _started = false;
  bool _disposed = false;
  bool _foreground = true;
  bool _musicEnabled = false;
  bool _soundEnabled = false;
  bool _musicPlaying = false;
  bool _musicEverStarted = false;
  bool _musicStartFailed = false;
  bool _syncAgain = false;
  int _tapIndex = 0;
  DateTime? _lastTap;

  bool get musicEnabled => _musicEnabled;
  bool get soundEnabled => _soundEnabled;

  void startForUser(String uid) {
    if (_disposed || _started) return;
    _started = true;
    _foreground = WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    GestureBinding.instance.pointerRouter.addGlobalRoute(_onPointerEvent);
    _audioConfigured = _configureAudio();

    _musicCompletion = _musicPlayer.onPlayerComplete.listen((_) {
      if (_disposed || !_musicEnabled || !_foreground) return;
      _musicPlaying = false;
      _musicEverStarted = false;
      _requestMusicSync();
    });
    _musicStateChanges = _musicPlayer.onPlayerStateChanged.listen((state) {
      // Some Android players pause without emitting a completion event when
      // another sound starts. Resume promptly if the user still wants music.
      if (_disposed || !_musicEnabled || !_foreground || _musicTask != null) {
        return;
      }
      if (state == PlayerState.paused || state == PlayerState.stopped) {
        _musicPlaying = false;
        _musicEverStarted = false;
        _requestMusicSync();
      }
    });
    // A second safeguard recovers players that silently end without emitting
    // an onPlayerComplete event. It never starts music while Settings is OFF.
    _musicHealthCheck = Timer.periodic(
      const Duration(seconds: 3), (_) => _keepMusicAlive());

    // Start silently, then honor the saved settings once loaded. This avoids
    // briefly playing music for someone who previously turned it off.
    _profile = FirebaseFirestore.instance.collection('users').doc(uid)
        .snapshots().listen((snapshot) {
      final raw = snapshot.data()?['settings'];
      final settings = raw is Map ? raw : const <String, dynamic>{};
      setPreferences(
        musicEnabled: settings['music'] != false,
        soundEnabled: settings['sound'] != false,
      );
    }, onError: (Object error) {
      debugPrint('Stepcoins audio settings could not be loaded: $error');
    });
  }

  Future<void> _configureAudio() async {
    try {
      await _musicPlayer.setAudioContext(_mixingContext(effect: false));
    } catch (error) {
      debugPrint('Stepcoins music audio context unavailable: $error');
    }
    for (final player in _tapPlayers) {
      try {
        await player.setAudioContext(_mixingContext(effect: true));
      } catch (error) {
        debugPrint('Stepcoins tap audio context unavailable: $error');
      }
    }
  }

  /// Called both by the Firestore listener and immediately on Settings taps.
  void setPreferences({bool? musicEnabled, bool? soundEnabled}) {
    if (_disposed) return;
    if (soundEnabled != null) _soundEnabled = soundEnabled;
    if (musicEnabled != null && musicEnabled != _musicEnabled) {
      _musicEnabled = musicEnabled;
      _musicStartFailed = false;
      _requestMusicSync();
    }
  }

  void _keepMusicAlive() {
    if (_disposed || !_started || !_musicEnabled || !_foreground ||
        _musicStartFailed || _musicTask != null) {
      return;
    }
    if (_musicPlayer.state != PlayerState.playing) {
      _musicPlaying = false;
      _musicEverStarted = false;
      _requestMusicSync();
    }
  }

  void onLifecycleChanged(AppLifecycleState state) {
    if (_disposed) return;
    final isForeground = state == AppLifecycleState.resumed;
    if (_foreground == isForeground) return;
    _foreground = isForeground;
    _requestMusicSync();
  }

  void _onPointerEvent(PointerEvent event) {
    if (_disposed) return;
    if (event is PointerDownEvent) {
      _pointerStarts[event.pointer] = _PointerStart(event.position, DateTime.now());
      // Browsers often block autoplay until a genuine gesture. Retry music
      // on a touch/click if its first launch was prevented by the browser.
      if (_musicEnabled && _foreground && !_musicPlaying) {
        _musicStartFailed = false;
        _requestMusicSync();
      }
      return;
    }

    if (event is PointerMoveEvent) {
      final start = _pointerStarts[event.pointer];
      if (start != null && (event.position - start.position).distance > 16) {
        start.moved = true;
      }
      return;
    }

    if (event is PointerCancelEvent) {
      _pointerStarts.remove(event.pointer);
      return;
    }

    if (event is PointerUpEvent) {
      final start = _pointerStarts.remove(event.pointer);
      if (!_soundEnabled || !_foreground || start == null || start.moved) {
        return;
      }
      final elapsed = DateTime.now().difference(start.time);
      if (elapsed > const Duration(milliseconds: 600) ||
          (event.position - start.position).distance > 16) {
        return; // Map drags, scrolls, long presses: no tap sound.
      }
      final now = DateTime.now();
      if (_lastTap != null &&
          now.difference(_lastTap!) < const Duration(milliseconds: 75)) {
        return; // Avoid harsh overlapping effects from multi-touch gestures.
      }
      _lastTap = now;
      unawaited(_playTap());
    }
  }

  Future<void> _playTap() async {
    if (_disposed || !_soundEnabled || !_foreground) return;
    final configured = _audioConfigured;
    if (configured != null) await configured;
    if (_disposed || !_soundEnabled || !_foreground) return;
    final player = _tapPlayers[_tapIndex++ % _tapPlayers.length];
    try {
      await player.play(AssetSource(_tapAsset), volume: 0.42);
    } catch (error) {
      debugPrint('Stepcoins tap sound unavailable: $error');
    }
  }

  void _requestMusicSync() {
    if (_disposed) return;
    _syncAgain = true;
    _musicTask ??= _syncMusic().whenComplete(() => _musicTask = null);
  }

  Future<void> _syncMusic() async {
    while (_syncAgain && !_disposed) {
      _syncAgain = false;
      if (!_musicEnabled) {
        // OFF in Settings means really stop; enabling starts the new song
        // from its beginning, and saved preferences remain authoritative.
        if (_musicPlaying || _musicEverStarted) {
          try {
            await _musicPlayer.stop();
          } catch (error) {
            debugPrint('Stepcoins music could not stop: $error');
          }
        }
        _musicPlaying = false;
        _musicEverStarted = false;
      } else if (!_foreground) {
        if (_musicPlaying) {
          try {
            await _musicPlayer.pause();
          } catch (error) {
            debugPrint('Stepcoins music could not pause: $error');
          }
          _musicPlaying = false;
        }
      } else if (!_musicPlaying && !_musicStartFailed) {
        try {
          final configured = _audioConfigured;
          if (configured != null) await configured;
          if (_disposed) return;
          await _musicPlayer.setReleaseMode(ReleaseMode.loop);
          await _musicPlayer.setVolume(0.34);
          if (_musicEverStarted &&
              _musicPlayer.state == PlayerState.paused) {
            await _musicPlayer.resume();
          } else {
            await _musicPlayer.play(AssetSource(_musicAsset));
            _musicEverStarted = true;
          }
          // Repeat the setting after source preparation for backends that
          // initialize their native player lazily when play() is first called.
          await _musicPlayer.setReleaseMode(ReleaseMode.loop);
          _musicPlaying = true;
          _musicStartFailed = false;
        } catch (error) {
          // E.g. blocked Chrome autoplay. Try again on the next real tap.
          debugPrint('Stepcoins music could not start: $error');
          _musicPlaying = false;
          _musicEverStarted = false;
          _musicStartFailed = true;
        }
      }
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    if (_started) {
      GestureBinding.instance.pointerRouter.removeGlobalRoute(_onPointerEvent);
    }
    _musicHealthCheck?.cancel();
    _pointerStarts.clear();
    await _profile?.cancel();
    await _musicCompletion?.cancel();
    await _musicStateChanges?.cancel();
    // Wait for any playback change before releasing the native players.
    final musicWork = _musicTask;
    if (musicWork != null) await musicWork;
    final configured = _audioConfigured;
    if (configured != null) await configured;
    try {
      await _musicPlayer.stop();
    } catch (_) { /* It may never have started. */ }
    await _musicPlayer.dispose();
    for (final player in _tapPlayers) {
      await player.dispose();
    }
  }
}

class _PointerStart {
  _PointerStart(this.position, this.time);

  final Offset position;
  final DateTime time;
  bool moved = false;
}
